import SwiftUI
import WebKit
import AVFoundation
import AVKit
import MediaPlayer
import LocalAuthentication
import PhotosUI
import UniformTypeIdentifiers
import UIKit

// MARK: - App Entry, Orientation & Background URLSession Delegate

final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = .portrait

    static func enforcePortraitLock() {
        orientationLock = .portrait
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: .portrait)
            scene.requestGeometryUpdate(prefs) { _ in }
        }
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        AppDelegate.orientationLock
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == BackgroundUploadManager.sessionIdentifier {
            BackgroundUploadManager.shared.handleBackgroundEvents(completionHandler: completionHandler)
        } else {
            completionHandler()
        }
    }
}

@main
struct VideoFinderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        URLCache.shared = URLCache(
            memoryCapacity: 64 * 1024 * 1024,
            diskCapacity: 256 * 1024 * 1024,
            diskPath: "vf_http_cache"
        )
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        } catch {
            // Non-fatal; playback continues with default audio session.
        }
        // Reconnect background upload session immediately on launch so in-flight transfers resume.
        _ = BackgroundUploadManager.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

// MARK: - Formatting Helpers

enum Formatters {
    static func byteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: max(0, bytes))
    }

    static func shortDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func originString(for url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }
}

// MARK: - App-Switcher Privacy Blur & Optional Face ID Lock

final class AppLockManager: ObservableObject {
    @Published var isLocked: Bool = false
    @Published var isAuthenticating: Bool = false
    @Published var isPrivacyCoverVisible: Bool = false
    @Published var authError: String?

    private var didEnterBackground = false

    func configureInitialState(requireBiometricLock: Bool) {
        if requireBiometricLock {
            isLocked = true
            authenticateIfNeeded(requireBiometricLock: true)
        } else {
            isLocked = false
            authError = nil
        }
    }

    func handleScenePhaseChange(_ phase: ScenePhase, requireBiometricLock: Bool) {
        switch phase {
        case .active:
            isPrivacyCoverVisible = false
            if requireBiometricLock && didEnterBackground {
                didEnterBackground = false
                isLocked = true
            }
            if requireBiometricLock && isLocked {
                authenticateIfNeeded(requireBiometricLock: true)
            }
        case .inactive:
            // Immediately cover the window before iOS captures the App Switcher preview.
            isPrivacyCoverVisible = true
        case .background:
            isPrivacyCoverVisible = true
            if requireBiometricLock {
                didEnterBackground = true
                isLocked = true
            }
        @unknown default:
            isPrivacyCoverVisible = true
        }
    }

    func handleToggleChanged(requireBiometricLock: Bool) {
        if !requireBiometricLock {
            isLocked = false
            authError = nil
            didEnterBackground = false
        }
    }

    func authenticateIfNeeded(requireBiometricLock: Bool) {
        guard requireBiometricLock, isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        authError = nil

        let context = LAContext()
        context.localizedCancelTitle = "Cancel"
        var error: NSError?

        let policy: LAPolicy
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
            policy = .deviceOwnerAuthenticationWithBiometrics
        } else if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            policy = .deviceOwnerAuthentication
        } else {
            DispatchQueue.main.async {
                self.isAuthenticating = false
                self.authError = error?.localizedDescription ?? "Face ID / Passcode authentication is unavailable on this device."
            }
            return
        }

        context.evaluatePolicy(policy, localizedReason: "Unlock VF Client") { [weak self] success, evalError in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isAuthenticating = false
                if success {
                    self.isLocked = false
                    self.authError = nil
                } else if let laError = evalError as? LAError,
                          laError.code == .userFallback || laError.code == .biometryLockout {
                    self.authenticateWithDevicePasscode()
                } else {
                    self.authError = evalError?.localizedDescription ?? "Authentication cancelled."
                }
            }
        }
    }

    private func authenticateWithDevicePasscode() {
        guard isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        let context = LAContext()
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock VF Client") { [weak self] success, evalError in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isAuthenticating = false
                if success {
                    self.isLocked = false
                    self.authError = nil
                } else {
                    self.authError = evalError?.localizedDescription ?? "Authentication failed."
                }
            }
        }
    }
}

struct PrivacyCoverOverlayView: View {
    let isLocked: Bool
    let isAuthenticating: Bool
    let authError: String?
    let onUnlock: () -> Void

    var body: some View {
        ZStack {
            Color(red: 12.0 / 255.0, green: 12.0 / 255.0, blue: 16.0 / 255.0)
                .ignoresSafeArea()
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: isLocked ? "lock.shield.fill" : "eye.slash.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.9))

                Text("VF Client")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)

                if isLocked {
                    if let error = authError, !error.isEmpty {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }

                    Button {
                        onUnlock()
                    } label: {
                        HStack(spacing: 8) {
                            if isAuthenticating {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Image(systemName: "faceid")
                            }
                            Text(isAuthenticating ? "Authenticating…" : "Unlock with Face ID")
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isAuthenticating)
                    .padding(.top, 4)
                }
            }
        }
    }
}

// MARK: - Native Player Request & Offline Video Cache Manager

struct VideoTimelineMarker: Equatable {
    let time: Double
    let kind: String
}

struct StoryboardSpriteMeta: Decodable {
    let tileW: Int
    let tileH: Int
    let cols: Int
    let rows: Int
    let count: Int
    let interval: Double
}

struct StoryboardSpriteData {
    let meta: StoryboardSpriteMeta
    let image: UIImage

    func tile(for seconds: Double) -> UIImage? {
        guard meta.count > 0, meta.cols > 0, meta.tileW > 0, meta.tileH > 0, let cg = image.cgImage else {
            return nil
        }
        let step = max(0.5, meta.interval)
        let idx = min(meta.count - 1, max(0, Int(floor(max(0, seconds) / step))))
        let col = idx % meta.cols
        let row = idx / meta.cols
        let rect = CGRect(x: col * meta.tileW, y: row * meta.tileH, width: meta.tileW, height: meta.tileH)
        guard rect.maxX <= CGFloat(cg.width) && rect.maxY <= CGFloat(cg.height),
              let cropped = cg.cropping(to: rect) else {
            return nil
        }
        return UIImage(cgImage: cropped)
    }
}

struct NativeVideoRequest: Equatable {
    let id = UUID()
    let url: URL
    let title: String
    let startTime: Double
    let headers: [String: String]
    var videoWidth: Int = 0
    var videoHeight: Int = 0
    var isPortraitVideo: Bool = false
    var markers: [VideoTimelineMarker] = []
    var startMuted: Bool = UserDefaults.standard.bool(forKey: "vfStartMuted")

    var isLocalOfflineFile: Bool {
        url.isFileURL
    }

    static func == (lhs: NativeVideoRequest, rhs: NativeVideoRequest) -> Bool {
        lhs.id == rhs.id
    }
}

struct OfflineVideoItem: Identifiable, Codable, Equatable {
    let id: String
    let title: String
    let url: String
    let filename: String
    let fileSize: Int64
    let savedAt: Date
    var duration: Double? = nil
    var isFavorite: Bool? = nil
    var watchCount: Int? = nil
    var creator: String? = nil
}

struct OfflineDownloadProgress: Equatable {
    let url: String
    let title: String
    let fractionCompleted: Double
    let writtenBytes: Int64
    let expectedBytes: Int64
}

final class OfflineVideoManager: NSObject, ObservableObject, URLSessionDownloadDelegate {
    @Published private(set) var items: [OfflineVideoItem] = []
    @Published private(set) var activeDownloads: [String: OfflineDownloadProgress] = [:]
    @Published var statusBanner: String?

    private struct TaskMeta {
        let id: String
        let url: String
        let title: String
        let filename: String
    }

    private let directoryURL: URL
    private let indexURL: URL
    private let stateLock = NSLock()
    private var taskMetaById: [Int: TaskMeta] = [:]
    private var tasksByURL: [String: URLSessionDownloadTask] = [:]
    private var bannerClearWorkItem: DispatchWorkItem?
    private lazy var downloadSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.directoryURL = docs.appendingPathComponent("OfflineVideos", isDirectory: true)
        self.indexURL = directoryURL.appendingPathComponent("index.json")
        super.init()
        ensureDirectoryExists()
        loadIndex()
    }

    @Published var isSyncingAutoPack = false

    @Published var isSyncingAutoPack = false

    var totalStorageBytes: Int64 {
        items.reduce(0) { $0 + max(0, $1.fileSize) }
    }

    func syncAutoOfflinePack(serverURL: String, token: String, source: String, maxCount: Int, maxGB: Double) {
        guard !isSyncingAutoPack else { return }
        var cleaned = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.contains("://") { cleaned = "http://" + cleaned }
        guard let base = URL(string: cleaned), let scheme = base.scheme, let host = base.host else {
            showBanner("Invalid server URL for Auto-Offline sync")
            return
        }
        let origin = base.port != nil ? "\(scheme)://\(host):\(base.port!)" : "\(scheme)://\(host)"
        guard let stateURL = URL(string: "\(origin)/api/state") else { return }

        isSyncingAutoPack = true
        showBanner("Syncing Auto-Offline Pack...")

        Task.detached(priority: .utility) { [weak self] in
            var req = URLRequest(url: stateURL)
            req.timeoutInterval = 25
            if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "X-Finder-Token") }
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawFiles = obj["files"] as? [[String: Any]] else {
                await MainActor.run {
                    self?.isSyncingAutoPack = false
                    self?.showBanner("Could not reach server for Auto-Offline Pack")
                }
                return
            }

            let candidates = rawFiles.filter { entry in
                if (entry["missing"] as? Bool) == true || (entry["hidden"] as? Bool) == true { return false }
                let storage = (entry["storage"] as? String) ?? "local"
                if storage == "cloud" { return false }
                if source == "favourites" {
                    return (entry["favorite"] as? Bool) == true
                }
                return true
            }
            let targetCount = max(1, min(20, maxCount))
            let capBytes = Int64(max(1.0, maxGB) * 1024.0 * 1024.0 * 1024.0)
            let picked = Array(candidates.prefix(targetCount))

            await MainActor.run {
                guard let self = self else { return }
                // Evict oldest saved items if total storage exceeds cap
                var currentBytes = self.totalStorageBytes
                if currentBytes > capBytes {
                    let oldestFirst = self.items.sorted { $0.savedAt < $1.savedAt }
                    for oldItem in oldestFirst {
                        if currentBytes <= capBytes { break }
                        currentBytes -= max(0, oldItem.fileSize)
                        self.delete(oldItem)
                    }
                }

                var queued = 0
                let headers = token.isEmpty ? [:] : ["X-Finder-Token": token]
                for entry in picked {
                    guard let vid = entry["id"] as? String,
                          let encoded = vid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                          let videoURL = URL(string: "\(origin)/video/\(encoded)") else { continue }
                    if self.savedItem(for: videoURL) != nil || self.activeDownload(for: videoURL) != nil {
                        continue
                    }
                    let title = (entry["name"] as? String) ?? "Video"
                    let vReq = NativeVideoRequest(url: videoURL, title: title, startTime: 0, headers: headers)
                    self.download(request: vReq)
                    queued += 1
                    if queued >= 4 { break }
                }
                self.isSyncingAutoPack = false
                self.showBanner(queued > 0 ? "Auto-Offline: downloading \(queued) video(s)" : "Auto-Offline Pack is up to date")
            }
        }
    }

    func enqueueSharedURLFromExtension(rawURL: String, priority: String, serverURL: String, token: String) {
        var cleaned = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.contains("://") { cleaned = "http://" + cleaned }
        guard let base = URL(string: cleaned), let scheme = base.scheme, let host = base.host else {
            showBanner("Set Server URL before sharing links")
            return
        }
        let origin = base.port != nil ? "\(scheme)://\(host):\(base.port!)" : "\(scheme)://\(host)"
        guard let endpoint = URL(string: "\(origin)/api/importer/enqueue") else { return }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "X-Finder-Token") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["url": rawURL, "priority": priority])
        showBanner("Sending shared link (\(priority))...")

        Task.detached { [weak self] in
            var msg = "Failed to queue shared link"
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                msg = "Queued in Importer (\(priority))"
            }
            await MainActor.run {
                self?.showBanner(msg)
            }
        }
    }

    func syncAutoOfflinePack(serverURL: String, token: String, source: String, maxCount: Int, maxGB: Double) {
        guard !isSyncingAutoPack else { return }
        var cleaned = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.contains("://") { cleaned = "http://" + cleaned }
        guard let base = URL(string: cleaned), let scheme = base.scheme, let host = base.host else {
            showBanner("Invalid server URL for Auto-Offline sync")
            return
        }
        let origin = base.port != nil ? "\(scheme)://\(host):\(base.port!)" : "\(scheme)://\(host)"
        guard let stateURL = URL(string: "\(origin)/api/state") else { return }

        isSyncingAutoPack = true
        showBanner("Syncing Auto-Offline Pack...")

        Task.detached(priority: .utility) { [weak self] in
            var req = URLRequest(url: stateURL)
            req.timeoutInterval = 25
            if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "X-Finder-Token") }
            guard let (data, resp) = try? await URLSession.shared.data(for: req),
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawFiles = obj["files"] as? [[String: Any]] else {
                await MainActor.run {
                    self?.isSyncingAutoPack = false
                    self?.showBanner("Could not reach server for Auto-Offline Pack")
                }
                return
            }

            let candidates = rawFiles.filter { entry in
                if (entry["missing"] as? Bool) == true || (entry["hidden"] as? Bool) == true { return false }
                let storage = (entry["storage"] as? String) ?? "local"
                if storage == "cloud" { return false }
                if source == "favourites" {
                    return (entry["favorite"] as? Bool) == true
                }
                return true
            }
            let targetCount = max(1, min(20, maxCount))
            let capBytes = Int64(max(1.0, maxGB) * 1024.0 * 1024.0 * 1024.0)
            let picked = Array(candidates.prefix(targetCount))

            await MainActor.run {
                guard let self = self else { return }
                // Evict oldest saved items if total storage exceeds cap
                var currentBytes = self.totalStorageBytes
                if currentBytes > capBytes {
                    let oldestFirst = self.items.sorted { $0.savedAt < $1.savedAt }
                    for oldItem in oldestFirst {
                        if currentBytes <= capBytes { break }
                        currentBytes -= max(0, oldItem.fileSize)
                        self.delete(oldItem)
                    }
                }

                var queued = 0
                let headers = token.isEmpty ? [:] : ["X-Finder-Token": token]
                for entry in picked {
                    guard let vid = entry["id"] as? String,
                          let encoded = vid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                          let videoURL = URL(string: "\(origin)/video/\(encoded)") else { continue }
                    if self.savedItem(for: videoURL) != nil || self.activeDownload(for: videoURL) != nil {
                        continue
                    }
                    let title = (entry["name"] as? String) ?? "Video"
                    let vReq = NativeVideoRequest(url: videoURL, title: title, startTime: 0, headers: headers)
                    self.download(request: vReq)
                    queued += 1
                    if queued >= 4 { break }
                }
                self.isSyncingAutoPack = false
                self.showBanner(queued > 0 ? "Auto-Offline: downloading \(queued) video(s)" : "Auto-Offline Pack is up to date")
            }
        }
    }

    func enqueueSharedURLFromExtension(rawURL: String, priority: String, serverURL: String, token: String) {
        var cleaned = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.contains("://") { cleaned = "http://" + cleaned }
        guard let base = URL(string: cleaned), let scheme = base.scheme, let host = base.host else {
            showBanner("Set Server URL before sharing links")
            return
        }
        let origin = base.port != nil ? "\(scheme)://\(host):\(base.port!)" : "\(scheme)://\(host)"
        guard let endpoint = URL(string: "\(origin)/api/importer/enqueue") else { return }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        if !token.isEmpty { req.setValue(token, forHTTPHeaderField: "X-Finder-Token") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["url": rawURL, "priority": priority])
        showBanner("Sending shared link (\(priority))...")

        Task.detached { [weak self] in
            var msg = "Failed to queue shared link"
            if let (_, resp) = try? await URLSession.shared.data(for: req),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                msg = "Queued in Importer (\(priority))"
            }
            await MainActor.run {
                self?.showBanner(msg)
            }
        }
    }

    func localURL(for item: OfflineVideoItem) -> URL {
        directoryURL.appendingPathComponent(item.filename)
    }

    func savedItem(for remoteURL: URL) -> OfflineVideoItem? {
        if remoteURL.isFileURL {
            return items.first { localURL(for: $0).standardizedFileURL == remoteURL.standardizedFileURL }
        }
        let target = remoteURL.absoluteString
        return items.first { $0.url == target }
    }

    func activeDownload(for remoteURL: URL) -> OfflineDownloadProgress? {
        activeDownloads[remoteURL.absoluteString]
    }

    func makeNativeRequest(for item: OfflineVideoItem) -> NativeVideoRequest {
        NativeVideoRequest(
            url: localURL(for: item),
            title: item.title,
            startTime: 0,
            headers: [:]
        )
    }

    func download(request: NativeVideoRequest) {
        guard !request.isLocalOfflineFile else { return }
        let urlString = request.url.absoluteString

        if savedItem(for: request.url) != nil {
            showBanner("Already saved offline.")
            return
        }

        stateLock.lock()
        let alreadyActive = tasksByURL[urlString] != nil
        stateLock.unlock()
        if alreadyActive { return }

        ensureDirectoryExists()

        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }

        let itemId = UUID().uuidString
        let filename = "\(itemId).mp4"
        let task = downloadSession.downloadTask(with: urlRequest)

        stateLock.lock()
        taskMetaById[task.taskIdentifier] = TaskMeta(
            id: itemId,
            url: urlString,
            title: request.title,
            filename: filename
        )
        tasksByURL[urlString] = task
        stateLock.unlock()

        DispatchQueue.main.async {
            self.activeDownloads[urlString] = OfflineDownloadProgress(
                url: urlString,
                title: request.title,
                fractionCompleted: 0,
                writtenBytes: 0,
                expectedBytes: 0
            )
            self.showBanner("Downloading for offline playback…")
        }

        task.resume()
    }

    func cancelDownload(for urlString: String) {
        stateLock.lock()
        let task = tasksByURL.removeValue(forKey: urlString)
        if let t = task {
            taskMetaById.removeValue(forKey: t.taskIdentifier)
        }
        stateLock.unlock()

        task?.cancel()
        DispatchQueue.main.async {
            self.activeDownloads.removeValue(forKey: urlString)
            self.showBanner("Offline download cancelled.")
        }
    }

    func delete(_ item: OfflineVideoItem) {
        let fileURL = localURL(for: item)
        try? FileManager.default.removeItem(at: fileURL)
        DispatchQueue.main.async {
            self.items.removeAll { $0.id == item.id }
            self.persistIndex()
        }
    }

    func delete(for remoteURL: URL) {
        if let item = savedItem(for: remoteURL) {
            delete(item)
            showBanner("Removed offline copy.")
        }
    }

    func deleteAll() {
        let snapshot = items
        for item in snapshot {
            try? FileManager.default.removeItem(at: localURL(for: item))
        }
        DispatchQueue.main.async {
            self.items.removeAll()
            self.persistIndex()
        }
    }

    private func ensureDirectoryExists() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    private func loadIndex() {
        guard FileManager.default.fileExists(atPath: indexURL.path),
              let data = try? Data(contentsOf: indexURL) else {
            items = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([OfflineVideoItem].self, from: data) else {
            items = []
            return
        }
        // Drop stale entries whose .mp4 files no longer exist on disk.
        let valid = decoded.filter { FileManager.default.fileExists(atPath: localURL(for: $0).path) }
        items = valid.sorted { $0.savedAt > $1.savedAt }
        if valid.count != decoded.count {
            persistIndex()
        }
    }

    private func persistIndex() {
        ensureDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func showBanner(_ text: String) {
        DispatchQueue.main.async {
            self.statusBanner = text
            self.bannerClearWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.statusBanner = nil
            }
            self.bannerClearWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: work)
        }
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        stateLock.lock()
        let meta = taskMetaById[downloadTask.taskIdentifier]
        stateLock.unlock()
        guard let meta = meta else { return }

        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        } else {
            fraction = 0
        }

        DispatchQueue.main.async {
            self.activeDownloads[meta.url] = OfflineDownloadProgress(
                url: meta.url,
                title: meta.title,
                fractionCompleted: fraction,
                writtenBytes: totalBytesWritten,
                expectedBytes: max(0, totalBytesExpectedToWrite)
            )
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        stateLock.lock()
        let meta = taskMetaById.removeValue(forKey: downloadTask.taskIdentifier)
        if let meta = meta {
            tasksByURL.removeValue(forKey: meta.url)
        }
        stateLock.unlock()

        guard let meta = meta else { return }

        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            DispatchQueue.main.async {
                self.activeDownloads.removeValue(forKey: meta.url)
                self.showBanner("Offline save failed (HTTP \(http.statusCode)).")
            }
            return
        }

        ensureDirectoryExists()
        let destinationURL = directoryURL.appendingPathComponent(meta.filename)
        try? FileManager.default.removeItem(at: destinationURL)

        do {
            try FileManager.default.moveItem(at: location, to: destinationURL)
            let attrs = try FileManager.default.attributesOfItem(atPath: destinationURL.path)
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

            let saved = OfflineVideoItem(
                id: meta.id,
                title: meta.title,
                url: meta.url,
                filename: meta.filename,
                fileSize: fileSize,
                savedAt: Date()
            )

            DispatchQueue.main.async {
                self.activeDownloads.removeValue(forKey: meta.url)
                self.items.removeAll { $0.url == saved.url }
                self.items.insert(saved, at: 0)
                self.persistIndex()
                self.showBanner("Saved offline (\(Formatters.byteCount(fileSize))).")
            }
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            DispatchQueue.main.async {
                self.activeDownloads.removeValue(forKey: meta.url)
                self.showBanner("Offline save failed: \(error.localizedDescription)")
            }
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error = error else { return }

        stateLock.lock()
        let meta = taskMetaById.removeValue(forKey: task.taskIdentifier)
        if let meta = meta {
            tasksByURL.removeValue(forKey: meta.url)
        }
        stateLock.unlock()

        guard let meta = meta else { return }
        let nsError = error as NSError
        DispatchQueue.main.async {
            self.activeDownloads.removeValue(forKey: meta.url)
            if nsError.domain != NSURLErrorDomain || nsError.code != NSURLErrorCancelled {
                self.showBanner("Offline save failed: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Background Uploads (URLSession Background Configuration + PhotosPicker)

struct PickedMediaFile: Transferable {
    let fileURL: URL
    let filename: String
    let isVideo: Bool

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try Self.stage(received: received, defaultExtension: "mp4", isVideo: true)
        }
        FileRepresentation(importedContentType: .image) { received in
            try Self.stage(received: received, defaultExtension: "jpg", isVideo: false)
        }
        FileRepresentation(importedContentType: .data) { received in
            let ext = received.file.pathExtension.lowercased()
            let videoExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "webm", "avi", "ts"]
            return try Self.stage(
                received: received,
                defaultExtension: ext.isEmpty ? "bin" : ext,
                isVideo: videoExts.contains(ext)
            )
        }
    }

    private static func stage(
        received: ReceivedTransferredFile,
        defaultExtension: String,
        isVideo: Bool
    ) throws -> PickedMediaFile {
        let dir = BackgroundUploadManager.stagingDirectoryURL
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let rawName = received.file.lastPathComponent
        let sanitizedName: String
        if rawName.isEmpty || rawName == "." {
            sanitizedName = "upload_\(Int(Date().timeIntervalSince1970)).\(defaultExtension)"
        } else if received.file.pathExtension.isEmpty {
            sanitizedName = "\(rawName).\(defaultExtension)"
        } else {
            sanitizedName = rawName
        }

        let stagedName = "\(UUID().uuidString)_\(sanitizedName)"
        let destination = dir.appendingPathComponent(stagedName)
        try FileManager.default.copyItem(at: received.file, to: destination)

        return PickedMediaFile(
            fileURL: destination,
            filename: sanitizedName,
            isVideo: isVideo
        )
    }
}

enum UploadStatus: String, Codable {
    case queued
    case uploading
    case completed
    case duplicate
    case failed
}

struct BackgroundUploadItem: Identifiable, Codable, Equatable {
    let id: String
    let filename: String
    let endpointURL: String
    let stagedFilename: String
    let fileSize: Int64
    let isVideo: Bool
    var status: UploadStatus
    var progress: Double
    var detail: String
    let createdAt: Date
}

final class BackgroundUploadManager: NSObject, ObservableObject, URLSessionTaskDelegate, URLSessionDataDelegate {
    static let sessionIdentifier = "com.frickenraygun.videofinder.upload"
    static let shared = BackgroundUploadManager()

    static var stagingDirectoryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("BackgroundUploads", isDirectory: true)
    }

    @Published private(set) var items: [BackgroundUploadItem] = []

    private let indexURL: URL
    private let stateLock = NSLock()
    private var responseBuffers: [String: Data] = [:]
    private var backgroundCompletionHandler: (() -> Void)?
    private lazy var uploadSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 60 * 60 * 4
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private override init() {
        let dir = Self.stagingDirectoryURL
        self.indexURL = dir.appendingPathComponent("uploads.json")
        super.init()
        ensureStagingDirectory()
        loadIndex()
        _ = uploadSession
        reconcilePendingTasks()
    }

    var activeCount: Int {
        items.filter { $0.status == .queued || $0.status == .uploading }.count
    }

    func handleBackgroundEvents(completionHandler: @escaping () -> Void) {
        stateLock.lock()
        backgroundCompletionHandler = completionHandler
        stateLock.unlock()
        _ = uploadSession
    }

    func enqueuePickedFile(
        _ file: PickedMediaFile,
        serverURL: String,
        endpointOverride: String? = nil,
        photoPath: String,
        videoPath: String,
        finderToken: String,
        cookieHeader: String?
    ) {
        let chosenPath: String
        if let override = endpointOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            chosenPath = override
        } else {
            chosenPath = file.isVideo ? videoPath : photoPath
        }

        guard let targetURL = buildUploadURL(serverURL: serverURL, endpointPath: chosenPath, filename: file.filename) else {
            try? FileManager.default.removeItem(at: file.fileURL)
            let failedItem = BackgroundUploadItem(
                id: UUID().uuidString,
                filename: file.filename,
                endpointURL: chosenPath,
                stagedFilename: "",
                fileSize: 0,
                isVideo: file.isVideo,
                status: .failed,
                progress: 0,
                detail: "Invalid server URL or upload endpoint.",
                createdAt: Date()
            )
            DispatchQueue.main.async {
                self.items.insert(failedItem, at: 0)
                self.persistIndex()
            }
            return
        }

        let fileSize = ((try? FileManager.default.attributesOfItem(atPath: file.fileURL.path)[.size]) as? NSNumber)?.int64Value ?? 0
        let itemId = UUID().uuidString
        let item = BackgroundUploadItem(
            id: itemId,
            filename: file.filename,
            endpointURL: targetURL.absoluteString,
            stagedFilename: file.fileURL.lastPathComponent,
            fileSize: fileSize,
            isVideo: file.isVideo,
            status: .queued,
            progress: 0,
            detail: "Queued for background upload…",
            createdAt: Date()
        )

        DispatchQueue.main.async {
            self.items.insert(item, at: 0)
            self.persistIndex()
        }

        startUploadTask(
            itemId: itemId,
            targetURL: targetURL,
            stagedFileURL: file.fileURL,
            finderToken: finderToken,
            cookieHeader: cookieHeader
        )
    }

    func retry(_ item: BackgroundUploadItem, finderToken: String, cookieHeader: String?) {
        guard item.status == .failed, !item.stagedFilename.isEmpty else { return }
        let stagedURL = Self.stagingDirectoryURL.appendingPathComponent(item.stagedFilename)
        guard FileManager.default.fileExists(atPath: stagedURL.path),
              let targetURL = URL(string: item.endpointURL) else {
            updateItem(id: item.id) {
                $0.detail = "Staged file is no longer available. Re-select the media to upload."
            }
            return
        }

        updateItem(id: item.id) {
            $0.status = .queued
            $0.progress = 0
            $0.detail = "Retrying background upload…"
        }

        startUploadTask(
            itemId: item.id,
            targetURL: targetURL,
            stagedFileURL: stagedURL,
            finderToken: finderToken,
            cookieHeader: cookieHeader
        )
    }

    func cancel(_ item: BackgroundUploadItem) {
        uploadSession.getAllTasks { [weak self] tasks in
            for task in tasks where task.taskDescription == item.id {
                task.cancel()
            }
            self?.removeStagedFile(named: item.stagedFilename)
            DispatchQueue.main.async {
                self?.items.removeAll { $0.id == item.id }
                self?.persistIndex()
            }
        }
    }

    func clearFinished() {
        let finished = items.filter { $0.status == .completed || $0.status == .duplicate || $0.status == .failed }
        for item in finished {
            removeStagedFile(named: item.stagedFilename)
        }
        DispatchQueue.main.async {
            self.items.removeAll { $0.status == .completed || $0.status == .duplicate || $0.status == .failed }
            self.persistIndex()
        }
    }

    private func startUploadTask(
        itemId: String,
        targetURL: URL,
        stagedFileURL: URL,
        finderToken: String,
        cookieHeader: String?
    ) {
        var request = URLRequest(url: targetURL)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")

        let trimmedToken = finderToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedToken.isEmpty {
            request.setValue(trimmedToken, forHTTPHeaderField: "X-Finder-Token")
        }
        if let origin = Formatters.originString(for: targetURL) {
            request.setValue(origin, forHTTPHeaderField: "Origin")
            request.setValue(origin + "/", forHTTPHeaderField: "Referer")
        }
        if let cookie = cookieHeader, !cookie.isEmpty {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        let task = uploadSession.uploadTask(with: request, fromFile: stagedFileURL)
        task.taskDescription = itemId
        task.resume()
    }

    private func buildUploadURL(serverURL: String, endpointPath: String, filename: String) -> URL? {
        let baseRaw = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !baseRaw.isEmpty else { return nil }
        let normalizedBase = baseRaw.contains("://") ? baseRaw : "http://" + baseRaw
        guard let baseURL = URL(string: normalizedBase), baseURL.host != nil else { return nil }

        let targetURL: URL?
        if endpointPath.contains("://") {
            targetURL = URL(string: endpointPath)
        } else {
            let cleanPath = endpointPath.hasPrefix("/") ? endpointPath : "/" + endpointPath
            targetURL = URL(string: cleanPath, relativeTo: baseURL)?.absoluteURL
        }
        guard let target = targetURL,
              var components = URLComponents(url: target, resolvingAgainstBaseURL: false) else {
            return nil
        }

        var queryItems = components.queryItems ?? []
        queryItems.removeAll { $0.name == "name" }
        queryItems.append(URLQueryItem(name: "name", value: filename))
        components.queryItems = queryItems
        return components.url
    }

    private func ensureStagingDirectory() {
        var dir = Self.stagingDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }

    private func removeStagedFile(named filename: String) {
        guard !filename.isEmpty else { return }
        let url = Self.stagingDirectoryURL.appendingPathComponent(filename)
        try? FileManager.default.removeItem(at: url)
    }

    private func loadIndex() {
        guard FileManager.default.fileExists(atPath: indexURL.path),
              let data = try? Data(contentsOf: indexURL) else {
            items = []
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        items = (try? decoder.decode([BackgroundUploadItem].self, from: data)) ?? []
    }

    private func persistIndex() {
        ensureStagingDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(items) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    private func reconcilePendingTasks() {
        uploadSession.getAllTasks { [weak self] tasks in
            guard let self = self else { return }
            let liveIds = Set(tasks.compactMap { $0.taskDescription })
            DispatchQueue.main.async {
                var changed = false
                for idx in self.items.indices {
                    if (self.items[idx].status == .queued || self.items[idx].status == .uploading),
                       !liveIds.contains(self.items[idx].id) {
                        self.items[idx].status = .failed
                        self.items[idx].detail = "Upload interrupted before completion. Tap Retry."
                        changed = true
                    }
                }
                if changed {
                    self.persistIndex()
                }
            }
        }
    }

    private func updateItem(id: String, mutate: @escaping (inout BackgroundUploadItem) -> Void) {
        DispatchQueue.main.async {
            guard let idx = self.items.firstIndex(where: { $0.id == id }) else { return }
            mutate(&self.items[idx])
            self.persistIndex()
        }
    }

    // MARK: - URLSessionTaskDelegate & URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        guard let itemId = task.taskDescription else { return }
        let fraction: Double
        if totalBytesExpectedToSend > 0 {
            fraction = min(1.0, max(0.0, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        } else {
            fraction = 0
        }
        let sentText = Formatters.byteCount(totalBytesSent)
        let totalText = totalBytesExpectedToSend > 0 ? Formatters.byteCount(totalBytesExpectedToSend) : "?"

        updateItem(id: itemId) { item in
            item.status = .uploading
            item.progress = fraction
            item.detail = "Uploading \(sentText) / \(totalText)"
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let itemId = dataTask.taskDescription else { return }
        stateLock.lock()
        var buffer = responseBuffers[itemId] ?? Data()
        if buffer.count < 65_536 {
            buffer.append(data.prefix(65_536 - buffer.count))
            responseBuffers[itemId] = buffer
        }
        stateLock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let itemId = task.taskDescription else { return }

        stateLock.lock()
        let responseData = responseBuffers.removeValue(forKey: itemId)
        stateLock.unlock()

        if let error = error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            updateItem(id: itemId) { item in
                item.status = .failed
                item.detail = error.localizedDescription
            }
            return
        }

        let httpStatus = (task.response as? HTTPURLResponse)?.statusCode ?? 200
        let json = responseData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

        if (200...299).contains(httpStatus) {
            let isDuplicate = (json?["duplicate"] as? Bool) ?? false
            DispatchQueue.main.async {
                if let idx = self.items.firstIndex(where: { $0.id == itemId }) {
                    let staged = self.items[idx].stagedFilename
                    self.items[idx].status = isDuplicate ? .duplicate : .completed
                    self.items[idx].progress = 1.0
                    self.items[idx].detail = isDuplicate ? "Already on server (duplicate)" : "Uploaded successfully"
                    self.persistIndex()
                    self.removeStagedFile(named: staged)
                }
            }
        } else {
            let serverMsg = (json?["error"] as? String)
                ?? (json?["message"] as? String)
                ?? "Server returned HTTP \(httpStatus)"
            updateItem(id: itemId) { item in
                item.status = .failed
                item.detail = serverMsg
            }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        stateLock.lock()
        let handler = backgroundCompletionHandler
        backgroundCompletionHandler = nil
        stateLock.unlock()

        DispatchQueue.main.async {
            handler?()
        }
    }
}

// MARK: - Native PHPicker Bridge Presenter (For JS-Triggered Background Uploads on iOS 16+)

final class NativeMediaPickerCoordinator: NSObject, PHPickerViewControllerDelegate {
    private var onPickedFiles: ([PickedMediaFile]) -> Void

    init(onPickedFiles: @escaping ([PickedMediaFile]) -> Void) {
        self.onPickedFiles = onPickedFiles
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard !results.isEmpty else { return }

        let group = DispatchGroup()
        let lock = NSLock()
        var staged: [PickedMediaFile] = []

        for result in results {
            let provider = result.itemProvider
            let typeId: String
            let isVideo: Bool
            let defaultExt: String

            if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) {
                typeId = UTType.movie.identifier
                isVideo = true
                defaultExt = "mp4"
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                typeId = UTType.image.identifier
                isVideo = false
                defaultExt = "jpg"
            } else {
                continue
            }

            group.enter()
            provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
                defer { group.leave() }
                guard let sourceURL = url else { return }
                do {
                    let dir = BackgroundUploadManager.stagingDirectoryURL
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let ext = sourceURL.pathExtension.isEmpty ? defaultExt : sourceURL.pathExtension
                    let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let baseName = (suggested?.isEmpty == false) ? suggested! : sourceURL.deletingPathExtension().lastPathComponent
                    let finalName = baseName.lowercased().hasSuffix(".\(ext.lowercased())") ? baseName : "\(baseName).\(ext)"
                    let stagedURL = dir.appendingPathComponent("\(UUID().uuidString)_\(finalName)")
                    try FileManager.default.copyItem(at: sourceURL, to: stagedURL)
                    let picked = PickedMediaFile(fileURL: stagedURL, filename: finalName, isVideo: isVideo)
                    lock.lock()
                    staged.append(picked)
                    lock.unlock()
                } catch {
                    // Skip unreadable asset without failing the remaining selections.
                }
            }
        }

        group.notify(queue: .main) {
            self.onPickedFiles(staged)
        }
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

private final class ClosureScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private let handler: (WKScriptMessage) -> Void

    init(_ handler: @escaping (WKScriptMessage) -> Void) {
        self.handler = handler
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        handler(message)
    }
}

final class WebViewStore: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, UIGestureRecognizerDelegate {
    @Published var isLoading = false {
        didSet {
            if !isLoading && (isPullRefreshing || pullRefreshProgress > 0) {
                isPullRefreshing = false
                pullRefreshProgress = 0
                pullThresholdReached = false
            }
        }
    }
    @Published var errorMessage: String?
    @Published var showSettings = false
    @Published var inAppBrowserItem: InAppBrowserItem?
    @Published var capturedFinderToken: String = UserDefaults.standard.string(forKey: "capturedFinderToken") ?? ""
    @Published var pullRefreshProgress: CGFloat = 0
    @Published var isPullRefreshing = false

    let webView: WKWebView
    var onOpenNativePlayer: ((NativeVideoRequest) -> Void)?
    var onPrewarmNativePlayer: ((URL, Double, [String: String]) -> Void)?
    var onJSRequestBackgroundUpload: ((String?, String?) -> Void)?

    // Kept unattached so WKWebView's fixed topbar never shifts from UIRefreshControl contentInset mutations.
    private let refreshControl = UIRefreshControl()
    private var scrollOffsetObservation: NSKeyValueObservation?
    private var pullThresholdReached = false
    private var isPullToRefreshAllowed = true
    private var isScrollLocked = false
    private var lastRequestedURL: String = ""
    private var isWebAudioSessionActive = false
    private var nativePlayerEnabled: Bool
    let matchFirefoxUA: Bool
    private var activePickerCoordinator: NativeMediaPickerCoordinator?

    private static let openPlayerHandler = "openNativePlayer"
    private static let prewarmPlayerHandler = "prewarmNativePlayer"
    private static let syncAuthHandler = "syncAuth"
    private static let backgroundUploadHandler = "openBackgroundUpload"
    private static let uiStateHandler = "uiState"

    init(initialURL: String, matchFirefoxUA: Bool, useNativePlayer: Bool) {
        self.nativePlayerEnabled = useNativePlayer
        self.matchFirefoxUA = matchFirefoxUA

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

        let weakProxy = WeakScriptMessageHandler(delegate: self)
        userContentController.add(weakProxy, name: Self.openPlayerHandler)
        userContentController.add(weakProxy, name: Self.prewarmPlayerHandler)
        userContentController.add(weakProxy, name: Self.syncAuthHandler)
        userContentController.add(weakProxy, name: Self.backgroundUploadHandler)
        let uiStateProxy = ClosureScriptMessageHandler { [weak self] message in
            self?.handleUIStateMessage(message.body)
        }
        userContentController.add(uiStateProxy, name: Self.uiStateHandler)

        let bgColor = UIColor(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0, alpha: 1.0)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.isOpaque = false
        webView.backgroundColor = bgColor
        webView.scrollView.backgroundColor = bgColor
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        webView.scrollView.bounces = true
        webView.scrollView.alwaysBounceVertical = true

        // Overlay-driven pull-to-refresh via KVO keeps fixed top/bottom docks rock-solid with zero contentInset shift.
        scrollOffsetObservation = webView.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            self?.handleScrollOffsetChange(scrollView)
        }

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
        scrollOffsetObservation?.invalidate()
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: Self.openPlayerHandler)
        controller.removeScriptMessageHandler(forName: Self.prewarmPlayerHandler)
        controller.removeScriptMessageHandler(forName: Self.syncAuthHandler)
        controller.removeScriptMessageHandler(forName: Self.backgroundUploadHandler)
        controller.removeScriptMessageHandler(forName: Self.uiStateHandler)
    }

    @Published var isMiniplayerPlaying: Bool = false

    func activateWebPlaybackAudioSession() {
        guard !isWebAudioSessionActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            isWebAudioSessionActive = true
        } catch {
            // Keep web playback active even if audio session update fails.
        }
    }

    func markWebAudioSessionInactive() {
        isWebAudioSessionActive = false
    }

    func prepareWebMiniplayerForBackgroundPiP() {
        activateWebPlaybackAudioSession()
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript("window.__vfMiniPrepareBackgroundPiP && window.__vfMiniPrepareBackgroundPiP();", completionHandler: nil)
        }
    }

    private func handleUIStateMessage(_ body: Any) {
        guard let dict = body as? [String: Any] else { return }
        let guideOpen = dict["guideOpen"] as? Bool ?? false
        let disablePullRefresh = dict["disablePullRefresh"] as? Bool ?? false
        let miniPlaying = dict["miniPlaying"] as? Bool ?? false
        let webVideoPlaying = dict["webVideoPlaying"] as? Bool ?? false
        if miniPlaying || webVideoPlaying {
            activateWebPlaybackAudioSession()
        }
        DispatchQueue.main.async {
            if self.isMiniplayerPlaying != miniPlaying {
                self.isMiniplayerPlaying = miniPlaying
            }
            self.isScrollLocked = guideOpen
            self.isPullToRefreshAllowed = !guideOpen && !disablePullRefresh
            let scrollEnabled = !guideOpen
            if self.webView.scrollView.isScrollEnabled != scrollEnabled {
                self.webView.scrollView.isScrollEnabled = scrollEnabled
            }
            let bouncesAllowed = !guideOpen && !disablePullRefresh
            if self.webView.scrollView.bounces != bouncesAllowed {
                self.webView.scrollView.bounces = bouncesAllowed
            }
            if !self.isPullToRefreshAllowed {
                if self.pullThresholdReached {
                    self.pullThresholdReached = false
                }
                if !self.isPullRefreshing && self.pullRefreshProgress != 0 {
                    self.pullRefreshProgress = 0
                }
            }
        }
    }

    private func handleScrollOffsetChange(_ scrollView: UIScrollView) {
        if scrollView.contentOffset.y >= 0 && pullRefreshProgress == 0 && !pullThresholdReached {
            return
        }
        guard isPullToRefreshAllowed, !isScrollLocked, !isPullRefreshing else { return }
        let pull = -scrollView.contentOffset.y
        if scrollView.isDragging {
            if pull > 10 {
                let progress = min(1.0, max(0.0, (pull - 10.0) / 68.0))
                if abs(progress - pullRefreshProgress) > 0.01 {
                    pullRefreshProgress = progress
                }
                if progress >= 1.0 && !pullThresholdReached {
                    pullThresholdReached = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } else if progress < 0.92 && pullThresholdReached {
                    pullThresholdReached = false
                }
            } else if pullRefreshProgress > 0 {
                pullRefreshProgress = 0
                pullThresholdReached = false
            }
        } else if pullThresholdReached {
            pullThresholdReached = false
            isPullRefreshing = true
            pullRefreshProgress = 1.0
            handlePullToRefresh(refreshControl)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self else { return }
                if !self.isLoading && self.isPullRefreshing {
                    self.isPullRefreshing = false
                    self.pullRefreshProgress = 0
                }
            }
        } else if pullRefreshProgress > 0 {
            pullRefreshProgress = 0
        }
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
          let lastSyncedToken = '';
          let lastHandoffAt = 0;

          function pushAuthToNative(token) {
            const clean = String(token || '').trim();
            if (!clean || clean === lastSyncedToken) return;
            lastSyncedToken = clean;
            try {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.syncAuth) {
                window.webkit.messageHandlers.syncAuth.postMessage({
                  token: clean,
                  origin: (location.origin && location.origin !== 'null') ? location.origin : ''
                });
              }
            } catch (_) {}
          }

          function probeAuthToken() {
            try {
              const metaPhone = document.querySelector('meta[name="finder-phone-token"]')?.content || '';
              const metaLocal = document.querySelector('meta[name="finder-token"]')?.content || '';
              const metaToken = (metaPhone || metaLocal).trim();
              if (metaToken) {
                capturedToken = metaToken;
                pushAuthToNative(capturedToken);
              }
              if (typeof window.authHeaders === 'function') {
                const ah = window.authHeaders({});
                if (ah && typeof ah === 'object') {
                  const t = ah['X-Finder-Token'] || ah['x-finder-token'];
                  if (t) {
                    capturedToken = String(t);
                    pushAuthToNative(capturedToken);
                  }
                }
              }
            } catch (_) {}
          }

          // Passively capture X-Finder-Token from outgoing same-origin fetches without altering requests.
          const origFetch = window.fetch;
          if (typeof origFetch === 'function') {
            window.fetch = function(input, init) {
              try {
                const hdrs = init && init.headers;
                if (hdrs) {
                  if (typeof Headers !== 'undefined' && hdrs instanceof Headers) {
                    const t = hdrs.get('X-Finder-Token') || hdrs.get('x-finder-token');
                    if (t) { capturedToken = String(t); pushAuthToNative(capturedToken); }
                  } else if (Array.isArray(hdrs)) {
                    for (const pair of hdrs) {
                      if (pair && String(pair[0]).toLowerCase() === 'x-finder-token' && pair[1]) {
                        capturedToken = String(pair[1]);
                        pushAuthToNative(capturedToken);
                      }
                    }
                  } else if (typeof hdrs === 'object') {
                    for (const k of Object.keys(hdrs)) {
                      if (k.toLowerCase() === 'x-finder-token' && hdrs[k]) {
                        capturedToken = String(hdrs[k]);
                        pushAuthToNative(capturedToken);
                      }
                    }
                  }
                }
              } catch (_) {}
              return origFetch.apply(this, arguments);
            };
          }

          // Expose helper so the web UI can trigger native background uploads directly.
          window.vfOpenBackgroundUpload = function(options) {
            probeAuthToken();
            try {
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.openBackgroundUpload) {
                window.webkit.messageHandlers.openBackgroundUpload.postMessage(options || {});
                return true;
              }
            } catch (_) {}
            return false;
          };

          function isSameOriginURL(targetUrl) {
            try {
              if (!targetUrl || !location.origin || location.origin === 'null') return false;
              return new URL(targetUrl, location.href).origin === location.origin;
            } catch (_) {
              return false;
            }
          }

          function collectHeaders(targetUrl) {
            const out = {};
            if (!isSameOriginURL(targetUrl)) return out;
            probeAuthToken();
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

          function isPreviewOrInlineVideo(video) {
            if (!(video instanceof HTMLVideoElement)) return true;
            if ((video.dataset && video.dataset.vfBypassNative === '1') || video.getAttribute('data-vf-bypass-native') === '1') {
              return true;
            }
            if (video.classList.contains('hover-video') || video.classList.contains('yt-short-video') || video.classList.contains('vf-miniplayer-video')) {
              return true;
            }
            if (video.closest && video.closest('#vfMiniplayer, .vf-miniplayer, .thumb, .yt-thumb, .yt-home-short-poster, .peek-media, .nested-peek, .highlight-card, .yt-short-frame, .preview-card, .duplicate-card')) {
              return true;
            }
            if (video.classList.contains('preview-player')) {
              return video.getAttribute('aria-hidden') === 'true';
            }
            if (!video.controls && (video.muted || video.defaultMuted || video.getAttribute('aria-hidden') === 'true')) {
              return true;
            }
            return false;
          }

          function isMainPlayerVideo(video) {
            if (isPreviewOrInlineVideo(video)) return false;
            return Boolean(video.controls || video.classList.contains('preview-player'));
          }

          function pushUIState() {
            try {
              if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.uiState || !document.body) return;
              const guideOpen = document.body.classList.contains('yt-guide-open');
              const page = document.body.dataset ? document.body.dataset.youtubePage : '';
              const modalOpen = Boolean(document.querySelector('dialog[open]'));
              const miniV = document.querySelector('#vfMiniplayer video');
              const miniPlaying = Boolean(miniV && !miniV.paused && !miniV.ended);
              const anyPlaying = miniPlaying || Array.from(document.querySelectorAll('video')).some(v => !v.paused && !v.ended && !v.muted);
              window.webkit.messageHandlers.uiState.postMessage({
                guideOpen: guideOpen,
                disablePullRefresh: guideOpen || page === 'shorts' || page === 'duplicates' || page === 'watch' || modalOpen,
                miniPlaying: miniPlaying,
                webVideoPlaying: anyPlaying
              });
            } catch (_) {}
          }
          window.__vfPushUIState = pushUIState;

          function installUIStateObserver() {
            if (!document.body || window.__vfUIStateObserver) return;
            pushUIState();
            const obs = new MutationObserver(pushUIState);
            obs.observe(document.body, { attributes: true, attributeFilter: ['class', 'data-youtube-page'] });
            window.__vfUIStateObserver = obs;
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
            const vw = Number(video.videoWidth) || 0;
            const vh = Number(video.videoHeight) || 0;
            const isPortrait = vh > vw && vh > 0;
            const startMutedEl = document.getElementById('startMuted');
            let startMutedPref = Boolean(startMutedEl && startMutedEl.checked);
            try {
              const storedMute = localStorage.getItem('videoFinder.startMuted');
              if (storedMute === '1') startMutedPref = true;
              else if (storedMute === '0' && !startMutedEl) startMutedPref = false;
            } catch (_) {}
            const shouldStartMuted = Boolean(startMutedPref || video.muted);
            const srcToStash = video.currentSrc || video.src;
            try {
              video.pause();
              if (srcToStash && !video.dataset.vfStashedSrc) {
                video.dataset.vfStashedSrc = srcToStash;
                video.removeAttribute('src');
                video.load();
              }
            } catch (_) {}

            const markers = typeof video.__vfMarkers === 'function' ? video.__vfMarkers() : [];

            window.webkit.messageHandlers.openNativePlayer.postMessage({
              url: url,
              title: resolveVideoTitle(video, url),
              currentTime: currentTime,
              videoWidth: vw,
              videoHeight: vh,
              isPortrait: isPortrait,
              markers: markers,
              startMutedPref: startMutedPref,
              startMuted: shouldStartMuted,
              muted: shouldStartMuted,
              cookie: document.cookie || '',
              headers: collectHeaders()
            });
            return true;
          }

          window.__vfOpenNativeForVideo = openNativeForVideo;

          window.__vfTryEnterFullscreenFromLandscape = function() {
            if (!window.__vfNativePlayerEnabled) return false;
            const v = document.querySelector('video.preview-player') || window.__vfLastVideoEl;
            if (!(v instanceof HTMLVideoElement) || !v.isConnected) return false;
            if (v.paused || v.ended) return false;
            if (isPreviewOrInlineVideo(v)) return false;
            const rect = v.getBoundingClientRect ? v.getBoundingClientRect() : null;
            if (!rect || rect.width < 80 || rect.height < 60) return false;
            return openNativeForVideo(v);
          };

          window.__vfNativePlayerSyncTime = function(seconds) {
            const v = window.__vfLastVideoEl;
            if (!v || !v.isConnected) return;
            try {
              if (Number.isFinite(seconds) && seconds >= 0) {
                v.currentTime = seconds;
                v.dispatchEvent(new Event('timeupdate'));
              }
            } catch (_) {}
          };

          window.__vfNativePlayerClosed = function(seconds, resumeInWeb) {
            const v = window.__vfLastVideoEl;
            if (!v || !v.isConnected) return;
            try {
              if (v.dataset.vfStashedSrc && !v.currentSrc && !v.src) {
                v.src = v.dataset.vfStashedSrc;
                delete v.dataset.vfStashedSrc;
                v.load();
              }
              if (Number.isFinite(seconds) && seconds >= 0) {
                v.currentTime = seconds;
                v.dispatchEvent(new Event('timeupdate'));
              }
              if (resumeInWeb) {
                const p = v.play();
                if (p && typeof p.catch === 'function') p.catch(() => {});
              } else {
                v.pause();
              }
            } catch (_) {}
          };

          document.addEventListener('DOMContentLoaded', function() {
            installUIStateObserver();
            setTimeout(probeAuthToken, 400);
          });
          window.addEventListener('load', function() {
            installUIStateObserver();
            setTimeout(probeAuthToken, 600);
          });

          // Pre-warm native AVURLAsset metadata/tracks as soon as the web player loads a main video.
          let lastPrewarmUrl = '';
          function prewarmNativeForVideo(video) {
            if (!window.__vfNativePlayerEnabled) return;
            if (!window.webkit || !window.webkit.messageHandlers || !window.webkit.messageHandlers.prewarmNativePlayer) return;
            if (!isMainPlayerVideo(video)) return;
            const url = resolveVideoURL(video);
            if (!url || url === lastPrewarmUrl) return;
            lastPrewarmUrl = url;
            try {
              window.webkit.messageHandlers.prewarmNativePlayer.postMessage({
                url: url,
                currentTime: Number.isFinite(video.currentTime) ? video.currentTime : 0,
                cookie: document.cookie || '',
                headers: collectHeaders()
              });
            } catch (_) {}
          }
          document.addEventListener('loadedmetadata', function(e) {
            if (e.target instanceof HTMLVideoElement) prewarmNativeForVideo(e.target);
          }, true);

          // Track active watch video without forcing fullscreen on play (plays inline like YouTube).
          document.addEventListener('play', function(e) {
            const target = e.target;
            if (target instanceof HTMLVideoElement && isMainPlayerVideo(target)) {
              target.playsInline = true;
              target.setAttribute('playsinline', '');
              target.setAttribute('webkit-playsinline', '');
              window.__vfLastVideoEl = target;
              prewarmNativeForVideo(target);
            }
          }, true);

          // Swipe UP fallback: ONLY triggers when the touch starts directly on the video viewport (never page/panel/controls).
          let vfSwipeUp = null;
          document.addEventListener('touchstart', function(e) {
            if (!window.__vfNativePlayerEnabled || e.touches.length !== 1) return;
            const el = e.target instanceof Element ? e.target : null;
            if (!el) return;
            if (el.closest && el.closest('.vf-swipe-fs-stage, button, a, input, select, textarea, .preview-timeline, .preview-controls, .card-copy, .card-details, .fs-rail-toggle, .touch-skip-message')) return;
            const picture = el.closest ? el.closest('.preview-picture') : null;
            const video = (el instanceof HTMLVideoElement && el.classList.contains('preview-player'))
              ? el
              : (picture ? picture.querySelector('video.preview-player') : null);
            if (!video || !isMainPlayerVideo(video)) return;
            const t = e.touches[0];
            const rect = video.getBoundingClientRect();
            if (!rect || rect.width < 120 || rect.height < 80) return;
            if (t.clientX < rect.left || t.clientX > rect.right || t.clientY < rect.top || t.clientY > rect.bottom) return;
            if (t.clientY > rect.bottom - 48) return;
            vfSwipeUp = { id: t.identifier, x: t.clientX, y: t.clientY, at: performance.now(), video: video };
          }, { passive: true, capture: true });
          document.addEventListener('touchend', function(e) {
            if (!vfSwipeUp) return;
            const s = vfSwipeUp;
            vfSwipeUp = null;
            if (!s.video.isConnected || performance.now() - s.at > 650) return;
            const t = Array.from(e.changedTouches).find(function(ct) { return ct.identifier === s.id; });
            if (!t) return;
            const dx = t.clientX - s.x;
            const dy = t.clientY - s.y;
            if (dy < -48 && Math.abs(dy) > Math.abs(dx) * 1.5) {
              openNativeForVideo(s.video);
            }
          }, { passive: true, capture: true });
          document.addEventListener('touchcancel', function() { vfSwipeUp = null; }, { passive: true });

          window.__vfNavigateHistory = function(direction) {
            try {
              if (typeof window.__vfSaveScrollBeforeHistoryNav === 'function') {
                window.__vfSaveScrollBeforeHistoryNav();
              }
              window.__vfExpectScrollRestore = true;
              if (direction < 0) history.back();
              else if (direction > 0) history.forward();
            } catch (_) {}
          };

          document.addEventListener('webkitbeginfullscreen', function(e) {
            const target = e.target;
            if (target instanceof HTMLVideoElement) {
              if (isPreviewOrInlineVideo(target)) {
                try { target.webkitExitFullscreen && target.webkitExitFullscreen(); } catch (_) {}
                return;
              }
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

    func syncNativePlayerProgress(at seconds: Double) {
        let safeSec = seconds.isFinite && seconds >= 0 ? seconds : 0
        let js = "window.__vfNativePlayerSyncTime && window.__vfNativePlayerSyncTime(\(safeSec));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func syncNativePlayerClosed(at seconds: Double, resumeInWeb: Bool) {
        let safeSec = seconds.isFinite && seconds >= 0 ? seconds : 0
        let js = "window.__vfNativePlayerClosed && window.__vfNativePlayerClosed(\(safeSec), \(resumeInWeb ? "true" : "false"));"
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    func fetchCookieHeader(for url: URL, completion: @escaping (String?) -> Void) {
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            let host = (url.host ?? "").lowercased()
            let matching = cookies.filter { cookie in
                let domain = cookie.domain.lowercased()
                if domain.hasPrefix(".") {
                    return host == String(domain.dropFirst()) || host.hasSuffix(domain)
                }
                return host == domain || host.hasSuffix("." + domain)
            }
            let cookieHeaders = HTTPCookie.requestHeaderFields(with: matching)
            DispatchQueue.main.async {
                completion(cookieHeaders["Cookie"])
            }
        }
    }

    func presentNativeMediaPicker(mediaType: String?, onPicked: @escaping ([PickedMediaFile]) -> Void) {
        guard let presenter = topViewController() else { return }
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.selectionLimit = 25
        switch (mediaType ?? "").lowercased() {
        case "images", "image", "photos":
            config.filter = .images
        case "videos", "video":
            config.filter = .videos
        default:
            config.filter = .any(of: [.images, .videos])
        }

        let coordinator = NativeMediaPickerCoordinator { [weak self] files in
            self?.activePickerCoordinator = nil
            onPicked(files)
        }
        activePickerCoordinator = coordinator

        let picker = PHPickerViewController(configuration: config)
        picker.delegate = coordinator
        presenter.present(picker, animated: true)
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

    private func saveCapturedToken(_ token: String) {
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        DispatchQueue.main.async {
            if self.capturedFinderToken != cleaned {
                self.capturedFinderToken = cleaned
                UserDefaults.standard.set(cleaned, forKey: "capturedFinderToken")
            }
        }
    }

    // MARK: - WKScriptMessageHandler

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        if message.name == Self.syncAuthHandler {
            if let body = message.body as? [String: Any],
               let token = body["token"] as? String {
                saveCapturedToken(token)
            }
            return
        }

        if message.name == Self.backgroundUploadHandler {
            let body = message.body as? [String: Any]
            let endpoint = body?["endpoint"] as? String
            let mediaType = body?["mediaType"] as? String
            DispatchQueue.main.async {
                self.onJSRequestBackgroundUpload?(endpoint, mediaType)
            }
            return
        }

        if message.name == Self.prewarmPlayerHandler {
            guard nativePlayerEnabled,
                  let body = message.body as? [String: Any],
                  let rawURL = body["url"] as? String,
                  let url = URL(string: rawURL) else {
                return
            }
            let startTime = body["currentTime"] as? Double ?? 0
            let jsCookie = (body["cookie"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var headers = body["headers"] as? [String: String] ?? [:]
            if let token = headers["X-Finder-Token"] ?? headers["x-finder-token"] {
                saveCapturedToken(token)
            }
            fetchCookieHeader(for: url) { [weak self] storeCookie in
                guard let self = self else { return }
                if let storeCookie = storeCookie, !storeCookie.isEmpty {
                    headers["Cookie"] = storeCookie
                } else if !jsCookie.isEmpty {
                    headers["Cookie"] = jsCookie
                }
                self.onPrewarmNativePlayer?(url, max(0, startTime), headers)
            }
            return
        }

        guard message.name == Self.openPlayerHandler,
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

        if let token = headers["X-Finder-Token"] ?? headers["x-finder-token"] {
            saveCapturedToken(token)
        }

        // Pull full WKHTTPCookieStore (including HttpOnly cookies) so AVURLAsset and offline saves authenticate cleanly.
        fetchCookieHeader(for: url) { [weak self] storeCookie in
            guard let self = self else { return }
            if let storeCookie = storeCookie, !storeCookie.isEmpty {
                headers["Cookie"] = storeCookie
            } else if !jsCookie.isEmpty {
                headers["Cookie"] = jsCookie
            }

            let vw = (body["videoWidth"] as? NSNumber)?.intValue ?? 0
            let vh = (body["videoHeight"] as? NSNumber)?.intValue ?? 0
            let isPortrait = (body["isPortrait"] as? Bool) ?? (vh > vw && vh > 0)
            let parsedPref = (body["startMutedPref"] as? Bool) ?? (body["startMutedPref"] as? NSNumber)?.boolValue
            if let pref = parsedPref {
                UserDefaults.standard.set(pref, forKey: "vfStartMuted")
            }
            let prefActive = parsedPref ?? UserDefaults.standard.bool(forKey: "vfStartMuted")
            let mutedFlag = (body["startMuted"] as? Bool)
                ?? (body["startMuted"] as? NSNumber)?.boolValue
                ?? (body["muted"] as? Bool)
                ?? (body["muted"] as? NSNumber)?.boolValue
                ?? false
            let startMuted = prefActive || mutedFlag
            let rawMarkers = body["markers"] as? [[String: Any]] ?? []
            let markers: [VideoTimelineMarker] = rawMarkers.compactMap { m in
                guard let t = (m["time"] as? NSNumber)?.doubleValue, t.isFinite, t >= 0 else { return nil }
                let k = (m["kind"] as? String) ?? "underwear"
                return VideoTimelineMarker(time: t, kind: k)
            }
            let request = NativeVideoRequest(
                url: url,
                title: resolvedTitle,
                startTime: max(0, startTime),
                headers: headers,
                videoWidth: vw,
                videoHeight: vh,
                isPortraitVideo: isPortrait,
                markers: markers,
                startMuted: startMuted
            )
            self.onOpenNativePlayer?(request)
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame == true,
           let targetURL = navigationAction.request.url,
           let scheme = targetURL.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let currentHost = webView.url?.host?.lowercased(),
           let targetHost = targetURL.host?.lowercased(),
           targetHost != currentHost {
            DispatchQueue.main.async {
                openURLInFirefox(targetURL) {
                    self.inAppBrowserItem = InAppBrowserItem(url: targetURL)
                }
            }
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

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
        let scheme = targetURL.scheme?.lowercased() ?? ""
        if targetURL.host?.lowercased() == webView.url?.host?.lowercased() {
            webView.load(navigationAction.request)
        } else if scheme == "http" || scheme == "https" {
            DispatchQueue.main.async {
                openURLInFirefox(targetURL) {
                    self.inAppBrowserItem = InAppBrowserItem(url: targetURL)
                }
            }
        } else {
            UIApplication.shared.open(targetURL, options: [:], completionHandler: nil)
        }
        return nil
    }

    func handoffPageToImporter(url: String, title: String, html: String) {
        let js = """
        if (typeof window.vfReceiveNativeHandoff === 'function') {
          window.vfReceiveNativeHandoff(pageUrl, pageTitle, pageHtml);
        } else {
          if (location.hash !== '#yt=importer') location.hash = '#yt=importer';
          window.postMessage({ type: 'VF_HANDOFF_PAGE', url: pageUrl, title: pageTitle, html: pageHtml }, '*');
        }
        """
        DispatchQueue.main.async {
            self.webView.callAsyncJavaScript(
                js,
                arguments: [
                    "pageUrl": url,
                    "pageTitle": title,
                    "pageHtml": html,
                ],
                in: nil,
                in: .page,
                completionHandler: nil
            )
        }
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

// MARK: - In-App Browser Sheet (Keeps Bookmarks / External Links Inside Video Finder + 1-Tap Importer Scan)

struct InAppBrowserItem: Identifiable, Equatable {
    let id = UUID()
    let url: URL
}

final class InAppBrowserStore: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var currentURL: URL
    @Published var pageTitle: String = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = true
    @Published var estimatedProgress: Double = 0

    let webView: WKWebView
    private var observations: [NSKeyValueObservation] = []

    init(initialURL: URL, matchFirefoxUA: Bool) {
        self.currentURL = initialURL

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

        let bgColor = UIColor(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0, alpha: 1.0)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = bgColor
        webView.scrollView.backgroundColor = bgColor

        observations = [
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                guard let url = wv.url else { return }
                DispatchQueue.main.async { self?.currentURL = url }
            },
            webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                let t = wv.title ?? ""
                DispatchQueue.main.async { self?.pageTitle = t }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                DispatchQueue.main.async { self?.canGoBack = wv.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                DispatchQueue.main.async { self?.canGoForward = wv.canGoForward }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                DispatchQueue.main.async { self?.isLoading = wv.isLoading }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                DispatchQueue.main.async { self?.estimatedProgress = wv.estimatedProgress }
            },
        ]

        webView.load(URLRequest(url: initialURL))
    }

    deinit {
        observations.forEach { $0.invalidate() }
    }

    func load(urlString: String) {
        var trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !trimmed.contains("://") {
            trimmed = "https://" + trimmed
        }
        guard let url = URL(string: trimmed) else { return }
        webView.load(URLRequest(url: url))
    }

    func capturePageForImporter(completion: @escaping (String, String, String) -> Void) {
        let fallbackURL = currentURL.absoluteString
        let fallbackTitle = pageTitle
        let js = """
        (() => ({
          url: location.href || '',
          title: document.title || '',
          html: document.documentElement ? document.documentElement.outerHTML : ''
        }))()
        """
        webView.evaluateJavaScript(js) { result, _ in
            DispatchQueue.main.async {
                if let dict = result as? [String: Any] {
                    let u = (dict["url"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackURL
                    let t = (dict["title"] as? String) ?? fallbackTitle
                    let h = (dict["html"] as? String) ?? ""
                    completion(u, t, h)
                } else {
                    completion(fallbackURL, fallbackTitle, "")
                }
            }
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let targetURL = navigationAction.request.url {
            let scheme = targetURL.scheme?.lowercased() ?? ""
            if scheme == "http" || scheme == "https" {
                webView.load(navigationAction.request)
            } else {
                UIApplication.shared.open(targetURL, options: [:], completionHandler: nil)
            }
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

private func openURLInFirefox(_ url: URL, fallback: (() -> Void)? = nil) {
    let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    if let encoded = url.absoluteString.addingPercentEncoding(withAllowedCharacters: allowed),
       let ffURL = URL(string: "firefox://open-url?url=\(encoded)"),
       UIApplication.shared.canOpenURL(ffURL) {
        UIApplication.shared.open(ffURL, options: [:], completionHandler: nil)
    } else if let fallback = fallback {
        fallback()
    } else {
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}

struct InAppBrowserSheet: View {
    let initialURL: URL
    let matchFirefoxUA: Bool
    let onClose: () -> Void
    let onScanInImporter: (String, String, String) -> Void

    @StateObject private var browser: InAppBrowserStore
    @State private var isEditingURL = false
    @State private var urlDraft = ""
    @State private var isCapturing = false
    @State private var copiedToast = false

    init(
        initialURL: URL,
        matchFirefoxUA: Bool,
        onClose: @escaping () -> Void,
        onScanInImporter: @escaping (String, String, String) -> Void
    ) {
        self.initialURL = initialURL
        self.matchFirefoxUA = matchFirefoxUA
        self.onClose = onClose
        self.onScanInImporter = onScanInImporter
        _browser = StateObject(wrappedValue: InAppBrowserStore(initialURL: initialURL, matchFirefoxUA: matchFirefoxUA))
    }

    private var displayHost: String {
        let host = browser.currentURL.host?.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        return (host?.isEmpty == false ? host! : browser.currentURL.absoluteString)
    }

    private func openInFirefox() {
        openURLInFirefox(browser.currentURL)
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar: Done | URL pill | Scan in Importer
            HStack(spacing: 10) {
                Button(action: onClose) {
                    Text("Done")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.10))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                if isEditingURL {
                    TextField("Enter URL", text: $urlDraft, onCommit: {
                        isEditingURL = false
                        browser.load(urlString: urlDraft)
                    })
                    .font(.system(size: 13))
                    .foregroundColor(.white)
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                } else {
                    Button {
                        urlDraft = browser.currentURL.absoluteString
                        isEditingURL = true
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: browser.currentURL.scheme?.lowercased() == "https" ? "lock.fill" : "globe")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.secondary)
                            Text(displayHost)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    guard !isCapturing else { return }
                    isCapturing = true
                    browser.capturePageForImporter { url, title, html in
                        isCapturing = false
                        onScanInImporter(url, title, html)
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isCapturing {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .scaleEffect(0.7)
                                .tint(.black)
                        } else {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.system(size: 13, weight: .bold))
                        }
                        Text("Scan")
                            .font(.system(size: 13, weight: .bold))
                    }
                    .foregroundColor(.black)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isCapturing)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0))

            // Thin loading progress bar
            if browser.isLoading && browser.estimatedProgress < 1.0 {
                GeometryReader { geo in
                    Rectangle()
                        .fill(Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0))
                        .frame(width: max(12, geo.size.width * CGFloat(browser.estimatedProgress)), height: 2)
                        .animation(.easeOut(duration: 0.18), value: browser.estimatedProgress)
                }
                .frame(height: 2)
                .background(Color.white.opacity(0.08))
            } else {
                Divider().background(Color.white.opacity(0.08))
            }

            // Live WKWebView
            ZStack(alignment: .top) {
                WebViewContainer(webView: browser.webView)
                    .ignoresSafeArea(.container, edges: [])

                if copiedToast {
                    Text("URL Copied")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.82))
                        .clipShape(Capsule())
                        .padding(.top, 10)
                        .transition(.opacity)
                }
            }

            // Bottom navigation toolbar
            Divider().background(Color.white.opacity(0.08))
            HStack {
                Button { browser.webView.goBack() } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 36)
                }
                .disabled(!browser.canGoBack)
                .foregroundColor(browser.canGoBack ? .white : .gray.opacity(0.45))

                Spacer()

                Button { browser.webView.goForward() } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 36)
                }
                .disabled(!browser.canGoForward)
                .foregroundColor(browser.canGoForward ? .white : .gray.opacity(0.45))

                Spacer()

                Button {
                    if browser.isLoading { browser.webView.stopLoading() }
                    else { browser.webView.reload() }
                } label: {
                    Image(systemName: browser.isLoading ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 36)
                }
                .foregroundColor(.white)

                Spacer()

                Button {
                    UIPasteboard.general.string = browser.currentURL.absoluteString
                    withAnimation { copiedToast = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        withAnimation { copiedToast = false }
                    }
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 36)
                }
                .foregroundColor(.white)

                Spacer()

                Menu {
                    Button {
                        openInFirefox()
                    } label: {
                        Label("Open in Firefox", systemImage: "flame")
                    }
                    Button {
                        UIApplication.shared.open(browser.currentURL, options: [:], completionHandler: nil)
                    } label: {
                        Label("Open in Safari", systemImage: "safari")
                    }
                } label: {
                    Image(systemName: "safari")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 36)
                        .foregroundColor(.white)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0))
        }
        .background(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0).ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

// MARK: - Native AVPlayer Controller (PiP + Range Streaming + Auto-Sync + Remote Controls)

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
    @Published var isMuted = false
    @Published var isLandscape = false
    @Published var isTempFastSpeed = false
    @Published var isSettingsMenuOpen = false
    @Published var isScreenLocked = false
    @Published var isMomentsOnly = false
    @Published var loopA: Double? = nil
    @Published var loopB: Double? = nil
    @Published var storyboardSprite: StoryboardSpriteData? = nil
    @Published var isGrabbingFrame = false
    @Published private(set) var isScrubbing = false
    private var lastAutoJumpAt: Date = .distantPast
    private var spriteLoadTask: Task<Void, Never>? = nil
    @Published var errorMessage: String?
    @Published var seekFeedbackText: String?
    @Published var seekFeedbackIsForward = true
    @Published var seekFeedbackPulseID: Int = 0
    @Published var aspectFeedbackText: String?

    static let availableRates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    let player = AVPlayer()
    var onTimeSync: ((Double) -> Void)?
    var onDismiss: ((Double, Bool) -> Void)?
    var onNativePlaybackStarted: ((NativeVideoRequest) -> Void)?
    private var recordedWatchForRequestID: UUID?
    var onRotateLandscapeWhileInline: (() -> Void)?

    private weak var attachedLayer: AVPlayerLayer?
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObservation: NSKeyValueObservation?
    private var pipSessionID: UUID?
    private var isRestoringFromPiP = false
    private var isPortraitVideo = false
    private var hasSeenLandscapeDeviceOrientation = false
    private var orientationApplied = false
    private var openedAt: Date = .distantPast
    private var fallbackAttemptedForCurrentRequest = false
    private var deviceOrientationObserver: NSObjectProtocol?
    private var audioInterruptionObserver: NSObjectProtocol?
    private var playerObservations: [NSKeyValueObservation] = []
    private var itemObservations: [NSKeyValueObservation] = []
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var hideControlsWorkItem: DispatchWorkItem?
    private var seekFeedbackWorkItem: DispatchWorkItem?
    private var aspectFeedbackWorkItem: DispatchWorkItem?
    private var accumulatedSeekSeconds: Int = 0
    private var wasControlsVisibleBeforeFastSpeed = false
    private var remoteCommandsConfigured = false
    private var lastSyncedWebTime: Double = -10
    private var prewarmedURL: URL?
    private var prewarmedAsset: AVURLAsset?
    private var prewarmedItem: AVPlayerItem?

    override init() {
        super.init()
        player.automaticallyWaitsToMinimizeStalling = true
        player.allowsExternalPlayback = true
        player.appliesMediaSelectionCriteriaAutomatically = false
        observePlayerState()
        observeDeviceOrientation()
        observeAudioSessionInterruptions()
    }

    deinit {
        if let token = timeObserver {
            player.removeTimeObserver(token)
        }
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
        }
        if let orientObs = deviceOrientationObserver {
            NotificationCenter.default.removeObserver(orientObs)
        }
        if let intObs = audioInterruptionObserver {
            NotificationCenter.default.removeObserver(intObs)
        }
    }

    private func observeAudioSessionInterruptions() {
        audioInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let self = self,
                  self.isMuted,
                  self.activeRequest != nil,
                  let info = notification.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
                return
            }
            if type == .began || type == .ended {
                self.activatePlaybackAudioSession()
                if self.isPlaying || type == .began {
                    self.player.playImmediately(atRate: self.playbackRate)
                }
            }
        }
    }

    private func observeDeviceOrientation() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        deviceOrientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            let orient = UIDevice.current.orientation
            if self.activeRequest != nil {
                if orient == .landscapeLeft || orient == .landscapeRight {
                    self.hasSeenLandscapeDeviceOrientation = true
                }
                // If a landscape video is in fullscreen horizontal and phone rotates from landscape back to vertical, exit fullscreen & resume inline.
                if orient == .portrait,
                   !self.isPortraitVideo,
                   self.isLandscape,
                   self.hasSeenLandscapeDeviceOrientation,
                   !self.isPiPActive,
                   Date().timeIntervalSince(self.openedAt) > 1.2 {
                    self.close(resumeInWeb: true)
                }
            } else if orient == .landscapeLeft || orient == .landscapeRight {
                // Turning the phone horizontal while on a Watch page automatically enters fullscreen.
                self.onRotateLandscapeWhileInline?()
            }
        }
    }

    private func activatePlaybackAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            let opts: AVAudioSession.CategoryOptions = isMuted ? [.mixWithOthers] : []
            try session.setCategory(.playback, mode: .moviePlayback, options: opts)
            try session.setActive(true)
        } catch {
            // Continue playback even if session activation logs an error.
        }
    }

    func attach(playerLayer: AVPlayerLayer) {
        playerLayer.player = player
        playerLayer.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect

        guard attachedLayer !== playerLayer else { return }
        if pipController?.isPictureInPictureActive == true {
            return
        }
        attachedLayer = playerLayer

        pipPossibleObservation?.invalidate()
        pipPossibleObservation = nil
        pipController = nil

        configurePiPController(for: playerLayer)
    }

    private func configurePiPController(for playerLayer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported(),
              let pip = AVPictureInPictureController(playerLayer: playerLayer) else {
            DispatchQueue.main.async {
                self.isPiPPossible = false
            }
            return
        }
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = true
        pip.requiresLinearPlayback = false
        pipController = pip
        pipPossibleObservation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            DispatchQueue.main.async {
                self?.isPiPPossible = ctrl.isPictureInPicturePossible
            }
        }
    }

    func prewarm(url: URL, startTime: Double, headers: [String: String]) {
        let work = { [weak self] in
            guard let self = self else { return }
            guard self.activeRequest == nil else { return }
            if self.prewarmedURL == url && self.prewarmedItem != nil {
                return
            }
            let options: [String: Any]? = !headers.isEmpty
                ? ["AVURLAssetHTTPHeaderFieldsKey": headers]
                : nil
            let asset = AVURLAsset(url: url, options: options)
            asset.loadValuesAsynchronously(forKeys: ["playable", "tracks", "duration"], completionHandler: nil)
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 3
            self.prewarmedURL = url
            self.prewarmedAsset = asset
            self.prewarmedItem = item
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    func open(_ request: NativeVideoRequest) {
        let startOnMain = { [weak self] in
            guard let self = self else { return }
            self.isMuted = request.startMuted
            self.player.isMuted = request.startMuted
            self.player.volume = request.startMuted ? 0.0 : 1.0
            self.activatePlaybackAudioSession()
            self.configureRemoteCommandsIfNeeded()
            self.clearItemObservers()
            self.lastSyncedWebTime = -10

            if self.pipController?.isPictureInPictureActive == true {
                self.isRestoringFromPiP = true
                self.pipController?.stopPictureInPicture()
            }

            self.activeRequest = request
            self.openedAt = Date()
            self.fallbackAttemptedForCurrentRequest = false
            self.isPortraitVideo = request.isPortraitVideo
            let devOrient = UIDevice.current.orientation
            self.hasSeenLandscapeDeviceOrientation = (devOrient == .landscapeLeft || devOrient == .landscapeRight)
            self.orientationApplied = false
            self.errorMessage = nil
            self.isBuffering = !request.isLocalOfflineFile
            self.isPiPActive = false
            self.isTempFastSpeed = false
            self.isSettingsMenuOpen = false
            self.isScreenLocked = false
            self.isMomentsOnly = false
            self.loopA = nil
            self.loopB = nil
            self.spriteLoadTask?.cancel()
            self.spriteLoadTask = nil
            self.storyboardSprite = nil
            self.isGrabbingFrame = false
            self.aspectFeedbackText = nil
            self.loadStoryboardSprite(for: request)
            self.currentTime = request.startTime
            self.duration = 0
            self.bufferedDuration = 0
            self.showControls = true
            if request.videoWidth > 0 && request.videoHeight > 0 {
                self.orientationApplied = true
                if request.isPortraitVideo {
                    self.isLandscape = false
                    self.requestOrientation(.portrait)
                } else {
                    self.isLandscape = true
                    self.requestOrientation(.landscapeRight)
                }
            } else {
                self.isLandscape = self.currentSceneIsLandscape()
            }

            let item: AVPlayerItem
            if !request.isLocalOfflineFile && self.prewarmedURL == request.url,
               let warmAsset = self.prewarmedAsset {
                item = AVPlayerItem(asset: warmAsset)
                self.prewarmedURL = nil
                self.prewarmedAsset = nil
                self.prewarmedItem = nil
            } else {
                let options: [String: Any]? = (!request.isLocalOfflineFile && !request.headers.isEmpty)
                    ? ["AVURLAssetHTTPHeaderFieldsKey": request.headers]
                    : nil
                let asset = AVURLAsset(url: request.url, options: options)
                item = AVPlayerItem(asset: asset)
            }
            if !request.isLocalOfflineFile {
                item.preferredForwardBufferDuration = 5.0
            }

            self.observeItem(item)
            self.player.replaceCurrentItem(with: item)
            self.player.isMuted = request.startMuted
            self.player.volume = request.startMuted ? 0.0 : 1.0
            if let layer = self.attachedLayer {
                layer.player = self.player
            }

            let enforceMuteAndPlay = { [weak self] in
                guard let self = self else { return }
                self.player.isMuted = self.isMuted
                self.player.volume = self.isMuted ? 0.0 : 1.0
                self.player.playImmediately(atRate: self.playbackRate)
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.player.isMuted = self.isMuted
                    self.player.volume = self.isMuted ? 0.0 : 1.0
                }
            }

            if request.startTime > 0.5 {
                let target = CMTime(seconds: request.startTime, preferredTimescale: 600)
                let tol: CMTime = request.isLocalOfflineFile ? .zero : CMTime(seconds: 0.25, preferredTimescale: 600)
                self.player.seek(to: target, toleranceBefore: tol, toleranceAfter: tol) { _ in
                    enforceMuteAndPlay()
                }
            } else {
                enforceMuteAndPlay()
            }

            self.scheduleAutoHideControls()
            self.updateNowPlayingInfo()
        }

        if Thread.isMainThread {
            startOnMain()
        } else {
            DispatchQueue.main.async(execute: startOnMain)
        }
    }

    func retryCurrent() {
        guard let req = activeRequest else { return }
        open(req)
    }

    func close(resumeInWeb: Bool = false) {
        let finalTime = currentTime
        let wasLocalOffline = activeRequest?.isLocalOfflineFile ?? false
        hideControlsWorkItem?.cancel()
        seekFeedbackWorkItem?.cancel()
        aspectFeedbackWorkItem?.cancel()

        isRestoringFromPiP = false
        pipSessionID = nil
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }

        player.pause()
        clearItemObservers()
        player.replaceCurrentItem(with: nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])

        AppDelegate.orientationLock = .portrait
        requestOrientation(.portrait)

        DispatchQueue.main.async {
            self.activeRequest = nil
            self.isPlaying = false
            self.isBuffering = false
            self.isPiPActive = false
            self.isTempFastSpeed = false
            self.isSettingsMenuOpen = false
            self.isScreenLocked = false
            self.isMomentsOnly = false
            self.loopA = nil
            self.loopB = nil
            self.spriteLoadTask?.cancel()
            self.spriteLoadTask = nil
            self.storyboardSprite = nil
            self.isGrabbingFrame = false
            self.isScrubbing = false
            self.errorMessage = nil
            self.seekFeedbackText = nil
            self.aspectFeedbackText = nil
            if !wasLocalOffline {
                self.onDismiss?(finalTime, resumeInWeb)
            }
        }
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            showControlsTemporarily(autoHide: false)
        } else {
            activatePlaybackAudioSession()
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
        if isPlaying && !isTempFastSpeed {
            player.rate = rate
        }
        updateNowPlayingInfo()
        scheduleAutoHideControls()
    }

    func setSettingsMenuOpen(_ open: Bool) {
        isSettingsMenuOpen = open
        if open {
            hideControlsWorkItem?.cancel()
            showControls = true
        } else {
            scheduleAutoHideControls()
        }
    }

    func beginTemporaryFastSpeed() {
        guard activeRequest != nil, errorMessage == nil, !isScrubbing, !isSettingsMenuOpen, isPlaying, !isTempFastSpeed else { return }
        hideControlsWorkItem?.cancel()
        wasControlsVisibleBeforeFastSpeed = showControls
        showControls = false
        isTempFastSpeed = true
        player.rate = 2.0
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func endTemporaryFastSpeed() {
        guard isTempFastSpeed else { return }
        isTempFastSpeed = false
        if isPlaying {
            player.rate = playbackRate
        }
        if wasControlsVisibleBeforeFastSpeed {
            showControlsTemporarily(autoHide: true)
        }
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
            seekFeedbackPulseID &+= 1
            UIImpactFeedbackGenerator(style: .light).impactOccurred()

            seekFeedbackWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.seekFeedbackText = nil
                self?.accumulatedSeekSeconds = 0
            }
            seekFeedbackWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.85, execute: item)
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
            guard let self = self else { return }
            self.updateNowPlayingInfo()
            if self.activeRequest?.isLocalOfflineFile == false {
                self.lastSyncedWebTime = clamped
                self.onTimeSync?(clamped)
            }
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
        guard isPlaying, !isScrubbing, !isTempFastSpeed, !isSettingsMenuOpen, errorMessage == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isPlaying, !self.isScrubbing, !self.isTempFastSpeed, !self.isSettingsMenuOpen, self.errorMessage == nil else { return }
            self.showControls = false
        }
        hideControlsWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: item)
    }

    func toggleMute() {
        isMuted.toggle()
        player.isMuted = isMuted
        player.volume = isMuted ? 0.0 : 1.0
        activatePlaybackAudioSession()
        scheduleAutoHideControls()
    }

    var hasActiveABLoop: Bool {
        if let a = loopA, let b = loopB, b > a + 0.4 { return true }
        return false
    }

    func setScreenLocked(_ locked: Bool) {
        isScreenLocked = locked
        if locked {
            isSettingsMenuOpen = false
            endTemporaryFastSpeed()
            showControls = true
            scheduleAutoHideControls()
        } else {
            showControls = true
            scheduleAutoHideControls()
        }
    }

    func toggleMomentsOnly() {
        let windows = mergedMomentWindows()
        guard !windows.isEmpty else { return }
        isMomentsOnly.toggle()
        if isMomentsOnly {
            loopA = nil
            loopB = nil
            let sec = currentTime
            let inside = windows.contains { sec >= $0.0 && sec <= $0.1 }
            if !inside, let first = windows.first {
                jumpSilently(to: first.0)
            }
            if !isPlaying {
                activatePlaybackAudioSession()
                player.playImmediately(atRate: playbackRate)
            }
        }
        scheduleAutoHideControls()
    }

    func setLoopPointA() {
        let sec = max(0, currentTime)
        loopA = sec
        if let b = loopB, b <= sec + 0.4 {
            loopB = nil
        }
        isMomentsOnly = false
        scheduleAutoHideControls()
    }

    func setLoopPointB() {
        let sec = max(0, currentTime)
        let startA = loopA ?? max(0, sec - 6.0)
        guard sec > startA + 0.4 else { return }
        loopA = startA
        loopB = sec
        isMomentsOnly = false
        jumpSilently(to: startA)
        if !isPlaying {
            activatePlaybackAudioSession()
            player.playImmediately(atRate: playbackRate)
        }
        scheduleAutoHideControls()
    }

    func clearABLoop() {
        loopA = nil
        loopB = nil
        isMomentsOnly = false
        scheduleAutoHideControls()
    }

    private func videoIdentifier(from url: URL) -> String? {
        let comps = url.pathComponents
        if let idx = comps.firstIndex(of: "video"), idx + 1 < comps.count {
            let vid = comps[idx + 1]
            return vid.isEmpty ? nil : vid
        }
        return nil
    }

    private func serverOrigin(from url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    private func loadStoryboardSprite(for request: NativeVideoRequest) {
        guard !request.isLocalOfflineFile,
              let vid = videoIdentifier(from: request.url),
              let origin = serverOrigin(from: request.url),
              let metaURL = URL(string: "\(origin)/thumb/\(vid)?sprite=meta"),
              let imgURL = URL(string: "\(origin)/thumb/\(vid)?sprite=1") else {
            return
        }
        let reqID = request.id
        let headers = request.headers
        spriteLoadTask?.cancel()
        spriteLoadTask = Task.detached(priority: .utility) { [weak self] in
            var metaReq = URLRequest(url: metaURL)
            metaReq.timeoutInterval = 35
            for (k, v) in headers { metaReq.setValue(v, forHTTPHeaderField: k) }
            guard let (metaData, metaResp) = try? await URLSession.shared.data(for: metaReq),
                  let httpMeta = metaResp as? HTTPURLResponse, httpMeta.statusCode == 200,
                  let meta = try? JSONDecoder().decode(StoryboardSpriteMeta.self, from: metaData),
                  !Task.isCancelled else {
                return
            }
            var imgReq = URLRequest(url: imgURL)
            imgReq.timeoutInterval = 35
            for (k, v) in headers { imgReq.setValue(v, forHTTPHeaderField: k) }
            guard let (imgData, imgResp) = try? await URLSession.shared.data(for: imgReq),
                  let httpImg = imgResp as? HTTPURLResponse, httpImg.statusCode == 200,
                  let image = UIImage(data: imgData),
                  !Task.isCancelled else {
                return
            }
            await MainActor.run {
                guard let self = self, self.activeRequest?.id == reqID else { return }
                self.storyboardSprite = StoryboardSpriteData(meta: meta, image: image)
            }
        }
    }

    func showTransientFeedback(_ text: String) {
        aspectFeedbackText = text
        aspectFeedbackWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.aspectFeedbackText = nil
        }
        aspectFeedbackWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    func grabCurrentFrameToPosts() {
        guard !isGrabbingFrame,
              let req = activeRequest,
              !req.isLocalOfflineFile,
              let vid = videoIdentifier(from: req.url),
              let origin = serverOrigin(from: req.url),
              let endpoint = URL(string: "\(origin)/api/video/frame-grab") else {
            return
        }
        let sec = max(0, currentTime)
        isGrabbingFrame = true
        setSettingsMenuOpen(false)
        showTransientFeedback("Saving frame to Posts...")

        var urlReq = URLRequest(url: endpoint)
        urlReq.httpMethod = "POST"
        urlReq.timeoutInterval = 25
        urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlReq.setValue(origin, forHTTPHeaderField: "Origin")
        for (k, v) in req.headers { urlReq.setValue(v, forHTTPHeaderField: k) }
        urlReq.httpBody = try? JSONSerialization.data(withJSONObject: ["id": vid, "time": sec])

        Task.detached { [weak self] in
            var msg = "Frame grab failed"
            if let (_, resp) = try? await URLSession.shared.data(for: urlReq),
               let http = resp as? HTTPURLResponse,
               (200...299).contains(http.statusCode) {
                msg = "Saved frame to Posts"
            }
            await MainActor.run {
                guard let self = self else { return }
                self.isGrabbingFrame = false
                self.showTransientFeedback(msg)
            }
        }
    }

    private func mergedMomentWindows() -> [(Double, Double)] {
        guard let markers = activeRequest?.markers, !markers.isEmpty else { return [] }
        let sorted = markers.map(\.time).filter { $0.isFinite && $0 >= 0 }.sorted()
        guard !sorted.isEmpty else { return [] }
        let cap = duration > 0 ? duration : Double.greatestFiniteMagnitude
        var windows: [(Double, Double)] = []
        for t in sorted {
            let s = max(0.0, t - 4.0)
            let e = min(cap, t + 8.0)
            if let last = windows.last, s <= last.1 + 0.5 {
                windows[windows.count - 1] = (last.0, max(last.1, e))
            } else {
                windows.append((s, e))
            }
        }
        return windows
    }

    private func jumpSilently(to seconds: Double) {
        let clamped = max(0.0, seconds)
        lastAutoJumpAt = Date()
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
    }

    private func handlePlaybackAutomation(at sec: Double) {
        guard Date().timeIntervalSince(lastAutoJumpAt) >= 0.45 else { return }
        if let a = loopA, let b = loopB, b > a + 0.4 {
            if sec >= b || sec < a - 0.6 {
                jumpSilently(to: a)
            }
            return
        }
        if isMomentsOnly {
            let windows = mergedMomentWindows()
            guard !windows.isEmpty else {
                isMomentsOnly = false
                return
            }
            let inWindow = windows.contains { sec >= $0.0 - 0.35 && sec <= $0.1 }
            if !inWindow {
                let next = windows.first { $0.0 > sec } ?? windows[0]
                jumpSilently(to: next.0)
            }
        }
    }

    func setAspectFill(_ fill: Bool, showBadge: Bool = false) {
        guard isAspectFill != fill || !showBadge else { return }
        isAspectFill = fill
        attachedLayer?.videoGravity = fill ? .resizeAspectFill : .resizeAspect
        if showBadge {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            aspectFeedbackText = fill ? "Zoomed to fill" : "Original"
            aspectFeedbackWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.aspectFeedbackText = nil
            }
            aspectFeedbackWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: item)
        }
        scheduleAutoHideControls()
    }

    func toggleAspectFill() {
        setAspectFill(!isAspectFill, showBadge: true)
    }

    func togglePictureInPicture() {
        activatePlaybackAudioSession()
        if pipController == nil, let layer = attachedLayer {
            configurePiPController(for: layer)
        }
        guard let pip = pipController else { return }
        if pip.isPictureInPictureActive {
            isRestoringFromPiP = true
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            pipSessionID = activeRequest?.id
            isRestoringFromPiP = false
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self = self else { return }
            if self.activeRequest == nil {
                AppDelegate.orientationLock = .portrait
            }
            self.refreshOrientationState()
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
                self.handlePlaybackAutomation(at: sec)
                // Auto-sync remote playback position back to WKWebView every ~5s.
                if self.activeRequest?.isLocalOfflineFile == false, abs(sec - self.lastSyncedWebTime) >= 5.0 {
                    self.lastSyncedWebTime = sec
                    self.onTimeSync?(sec)
                }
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
                    if let req = self.activeRequest, self.recordedWatchForRequestID != req.id {
                        self.recordedWatchForRequestID = req.id
                        self.onNativePlaybackStarted?(req)
                    }
                case .waitingToPlayAtSpecifiedRate:
                    self.isBuffering = true
                case .paused:
                    self.isPlaying = false
                    self.isBuffering = false
                    if self.isTempFastSpeed {
                        self.isTempFastSpeed = false
                    }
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
                    if !self.orientationApplied {
                        let sz = item.presentationSize
                        if sz.width > 0 && sz.height > 0 {
                            self.orientationApplied = true
                            self.isPortraitVideo = sz.height > sz.width
                            if self.isPortraitVideo {
                                self.isLandscape = false
                                self.requestOrientation(.portrait)
                            } else {
                                self.isLandscape = true
                                self.requestOrientation(.landscapeRight)
                            }
                        }
                    }
                    item.asset.loadMediaSelectionGroup(for: .legible) { group, _ in
                        if let group {
                            DispatchQueue.main.async {
                                item.select(nil, in: group)
                            }
                        }
                    }
                    self.errorMessage = nil
                    self.updateNowPlayingInfo()
                case .failed:
                    if !self.fallbackAttemptedForCurrentRequest, let req = self.activeRequest, !req.isLocalOfflineFile {
                        self.fallbackAttemptedForCurrentRequest = true
                        let rawPath = req.url.path
                        if let match = rawPath.range(of: #"^/video/([^/?#]+)"#, options: .regularExpression) {
                            let videoId = String(rawPath[match].dropFirst("/video/".count))
                            var comps = URLComponents(url: req.url, resolvingAgainstBaseURL: false)
                            comps?.path = "/video-hls/\(videoId)/index.m3u8"
                            if let hlsURL = comps?.url, hlsURL != req.url {
                                let opts: [String: Any]? = !req.headers.isEmpty ? ["AVURLAssetHTTPHeaderFieldsKey": req.headers] : nil
                                let hlsItem = AVPlayerItem(asset: AVURLAsset(url: hlsURL, options: opts))
                                hlsItem.preferredForwardBufferDuration = 12
                                self.clearItemObservers()
                                self.observeItem(hlsItem)
                                self.player.replaceCurrentItem(with: hlsItem)
                                if self.currentTime > 0.5 {
                                    self.player.seek(to: CMTime(seconds: self.currentTime, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                                        self?.player.playImmediately(atRate: self?.playbackRate ?? 1.0)
                                    }
                                } else {
                                    self.player.playImmediately(atRate: self.playbackRate)
                                }
                                return
                            }
                        }
                    }
                    let nsErr = item.error as NSError?
                    let underlying = nsErr?.userInfo[NSUnderlyingErrorKey] as? NSError
                    let lastLog = item.errorLog()?.events.last
                    print(
                        "[NativePlayer] FAILED url=\((item.asset as? AVURLAsset)?.url.absoluteString ?? "nil")",
                        "domain=\(nsErr?.domain ?? "nil") code=\(nsErr?.code ?? 0)",
                        "underlying=\(underlying?.domain ?? "nil"):\(underlying?.code ?? 0)",
                        "httpStatus=\(lastLog?.errorStatusCode ?? 0)",
                        "comment=\(lastLog?.errorComment ?? "none")"
                    )
                    self.isBuffering = false
                    self.isPlaying = false
                    self.showControls = true
                    let codeTag = nsErr.map { " (\($0.domain) \($0.code))" } ?? ""
                    self.errorMessage = (nsErr?.localizedDescription ?? "Unable to play this video natively.") + codeTag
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
            self?.isTempFastSpeed = false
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
            self.activatePlaybackAudioSession()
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
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? (isTempFastSpeed ? 2.0 : playbackRate) : 0.0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.pipSessionID = self.activeRequest?.id
            self.isRestoringFromPiP = false
            self.isSettingsMenuOpen = false
            self.endTemporaryFastSpeed()
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.isPiPActive = true
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            let wasRestoring = self.isRestoringFromPiP
            let stoppedSession = self.pipSessionID
            self.isRestoringFromPiP = false
            self.pipSessionID = nil
            self.isPiPActive = false
            if !wasRestoring, let stoppedSession, self.activeRequest?.id == stoppedSession {
                self.close(resumeInWeb: false)
            }
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.isPiPActive = false
            self.isRestoringFromPiP = false
            self.pipSessionID = nil
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        DispatchQueue.main.async {
            self.isRestoringFromPiP = true
            self.isPiPActive = false
            self.showControlsTemporarily(autoHide: true)
            DispatchQueue.main.async {
                completionHandler(true)
            }
        }
    }
}

// MARK: - Native Player Surface, AirPlay, Gesture Layer & YouTube-Style Overlay UI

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

struct AirPlayRoutePickerView: UIViewRepresentable, Equatable {
    static func == (lhs: AirPlayRoutePickerView, rhs: AirPlayRoutePickerView) -> Bool {
        true
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = true
        picker.backgroundColor = .clear
        picker.tintColor = .white
        picker.activeTintColor = .white
        context.coordinator.attach(to: picker)
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
    }

    final class Coordinator: NSObject {
        private weak var picker: AVRoutePickerView?
        private var routeObserver: NSObjectProtocol?
        private static let finderPink = UIColor(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0, alpha: 1.0)

        func attach(to picker: AVRoutePickerView) {
            self.picker = picker
            applyRouteTint()
            if routeObserver == nil {
                routeObserver = NotificationCenter.default.addObserver(
                    forName: AVAudioSession.routeChangeNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.applyRouteTint()
                }
            }
        }

        private func applyRouteTint() {
            guard let picker else { return }
            let isAirPlayVideoActive = AVAudioSession.sharedInstance().currentRoute.outputs.contains {
                $0.portType == .airPlay
            }
            let targetActiveColor: UIColor = isAirPlayVideoActive ? Self.finderPink : .white
            guard picker.activeTintColor != targetActiveColor else { return }
            UIView.performWithoutAnimation {
                picker.tintColor = .white
                picker.activeTintColor = targetActiveColor
            }
        }

        deinit {
            if let routeObserver {
                NotificationCenter.default.removeObserver(routeObserver)
            }
        }
    }
}

struct PlayerGestureOverlay: UIViewRepresentable {
    var onTap: (CGPoint, CGSize) -> Void
    var onLongPressChanged: (Bool) -> Void
    var onPinchZoom: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap, onLongPressChanged: onLongPressChanged, onPinchZoom: onPinchZoom)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isMultipleTouchEnabled = true

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        tap.numberOfTapsRequired = 1
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator

        let longPress = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleLongPress(_:)))
        longPress.minimumPressDuration = 0.35
        longPress.allowableMovement = 22
        longPress.cancelsTouchesInView = false
        longPress.delegate = context.coordinator

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.cancelsTouchesInView = false
        pinch.delegate = context.coordinator

        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(pinch)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onLongPressChanged = onLongPressChanged
        context.coordinator.onPinchZoom = onPinchZoom
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: (CGPoint, CGSize) -> Void
        var onLongPressChanged: (Bool) -> Void
        var onPinchZoom: (Bool) -> Void
        private var pinchHandled = false

        init(
            onTap: @escaping (CGPoint, CGSize) -> Void,
            onLongPressChanged: @escaping (Bool) -> Void,
            onPinchZoom: @escaping (Bool) -> Void
        ) {
            self.onTap = onTap
            self.onLongPressChanged = onLongPressChanged
            self.onPinchZoom = onPinchZoom
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended, let view = recognizer.view else { return }
            onTap(recognizer.location(in: view), view.bounds.size)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            switch recognizer.state {
            case .began:
                onLongPressChanged(true)
            case .ended, .cancelled, .failed:
                onLongPressChanged(false)
            default:
                break
            }
        }

        @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                pinchHandled = false
            case .changed:
                guard !pinchHandled else { return }
                if recognizer.scale > 1.14 {
                    pinchHandled = true
                    onPinchZoom(true)
                } else if recognizer.scale < 0.88 {
                    pinchHandled = true
                    onPinchZoom(false)
                }
            case .ended, .cancelled, .failed:
                pinchHandled = false
            default:
                break
            }
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            otherGestureRecognizer is UIPanGestureRecognizer
        }
    }
}

struct NativePlayerOverlayView: View {
    @ObservedObject var controller: NativePlayerController
    @ObservedObject var offlineManager: OfflineVideoManager

    @State private var dragOffset: CGFloat = 0
    @State private var lastTapDate: Date = .distantPast
    @State private var lastTapZone: Int = 0
    @State private var pendingSingleTap: DispatchWorkItem?

    var body: some View {
        GeometryReader { geo in
            let dismissProgress = min(1.0, max(0.0, dragOffset / 300.0))

            ZStack {
                Color.black
                    .ignoresSafeArea()
                    .opacity(Double(max(0.2, 1.0 - (dismissProgress * 0.75))))

                NativePlayerSurface(controller: controller)
                    .ignoresSafeArea()

                // Native UIKit gesture surface: tap/double-tap seek, hold-for-2x speed, pinch-to-zoom Fit/Fill.
                PlayerGestureOverlay(
                    onTap: { location, size in
                        if controller.isScreenLocked {
                            controller.toggleControls()
                        } else {
                            handleSurfaceTap(at: location, in: size)
                        }
                    },
                    onLongPressChanged: { active in
                        guard !controller.isScreenLocked else { return }
                        if active {
                            pendingSingleTap?.cancel()
                            pendingSingleTap = nil
                            controller.beginTemporaryFastSpeed()
                        } else {
                            controller.endTemporaryFastSpeed()
                        }
                    },
                    onPinchZoom: { fill in
                        guard !controller.isScreenLocked else { return }
                        controller.setAspectFill(fill, showBadge: true)
                    }
                )
                .ignoresSafeArea()

                // Fluid YouTube-style expanding double-tap +/-10s seek ripple.
                if let feedback = controller.seekFeedbackText {
                    FluidSeekRippleView(
                        feedback: feedback,
                        forward: controller.seekFeedbackIsForward,
                        pulseID: controller.seekFeedbackPulseID,
                        size: geo.size
                    )
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // YouTube-style top pill for long-press "2x Speed >>" or pinch Fit/Fill feedback.
                if controller.isTempFastSpeed || controller.aspectFeedbackText != nil {
                    VStack {
                        HStack(spacing: 6) {
                            if controller.isTempFastSpeed {
                                Text("2x Speed")
                                    .font(.caption.weight(.bold))
                                Image(systemName: "forward.fill")
                                    .font(.system(size: 10, weight: .bold))
                            } else if let aspectText = controller.aspectFeedbackText {
                                Text(aspectText)
                                    .font(.caption.weight(.bold))
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.72), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))
                        .padding(.top, 16)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // Unified high-quality Main Animation loader during initial load & mid-stream buffering.
                if controller.isBuffering && controller.errorMessage == nil {
                    PantsPullLoadingView(compact: false, mainOnly: true, videoOverlay: true)
                        .id(controller.activeRequest?.id)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.opacity.animation(.easeInOut(duration: 0.14)))
                }

                // Floating unlock pill when Screen Lock is active.
                if controller.isScreenLocked && controller.showControls && controller.errorMessage == nil {
                    VStack {
                        Spacer()
                        Button {
                            controller.setScreenLocked(false)
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "lock.fill")
                                    .font(.system(size: 13, weight: .bold))
                                Text("Screen Locked • Tap to Unlock")
                                    .font(.caption.weight(.bold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.black.opacity(0.76), in: Capsule())
                            .overlay(Capsule().stroke(Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0).opacity(0.65), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 30)
                    }
                    .transition(.opacity)
                }

                // Main YouTube iOS-style translucent scrim + controls.
                if controller.showControls && controller.errorMessage == nil && !controller.isTempFastSpeed && !controller.isScreenLocked {
                    ZStack {
                        Color.black.opacity(0.36)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)

                        VStack(spacing: 0) {
                            LinearGradient(
                                colors: [Color.black.opacity(0.65), Color.clear],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 100)
                            Spacer()
                            LinearGradient(
                                colors: [Color.clear, Color.black.opacity(0.78)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .frame(height: 140)
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)

                        VStack(spacing: 0) {
                            topBar
                            Spacer()
                            centerControls
                            Spacer()
                            bottomBar
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 12)
                    }
                    .transition(.opacity)
                }

                // Brief offline download toast banner.
                if let banner = offlineManager.statusBanner {
                    VStack {
                        Spacer()
                        Text(banner)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, controller.showControls ? 96 : 28)
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
                }

                // Playback Speed & Offline settings overlay (unaffected by 0.25s playback ticks).
                if controller.isSettingsMenuOpen && controller.errorMessage == nil {
                    ZStack(alignment: .bottom) {
                        Color.black.opacity(0.45)
                            .ignoresSafeArea()
                            .onTapGesture {
                                controller.setSettingsMenuOpen(false)
                            }

                        playerSettingsSheet
                            .padding(.horizontal, 12)
                            .padding(.bottom, 12)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    .zIndex(30)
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

                            if controller.activeRequest?.isLocalOfflineFile == false {
                                Button("Web Player") {
                                    controller.close(resumeInWeb: true)
                                }
                                .buttonStyle(.bordered)
                                .tint(.white)
                            }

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
            .scaleEffect(1.0 - (dismissProgress * 0.06))
            .offset(y: dragOffset)
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onChanged { value in
                        guard !controller.isScrubbing, !controller.isTempFastSpeed, !controller.isSettingsMenuOpen, !controller.isScreenLocked else { return }
                        let dy = value.translation.height
                        let dx = abs(value.translation.width)
                        if dy > 0 && dy > dx * 1.4 {
                            dragOffset = dy
                        }
                    }
                    .onEnded { value in
                        guard dragOffset > 0 else { return }
                        let dy = value.translation.height
                        let predicted = value.predictedEndTranslation.height
                        if dragOffset > 115 || (dy > 55 && predicted > 250) {
                            controller.close(resumeInWeb: false)
                        }
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                            dragOffset = 0
                        }
                    }
            )
            .onChange(of: geo.size) { _ in
                controller.refreshOrientationState()
            }
        }
        .animation(.easeInOut(duration: 0.18), value: controller.showControls)
        .animation(.easeInOut(duration: 0.15), value: controller.seekFeedbackText)
        .animation(.easeInOut(duration: 0.15), value: controller.isTempFastSpeed)
        .animation(.easeInOut(duration: 0.18), value: controller.aspectFeedbackText)
        .animation(.easeInOut(duration: 0.2), value: controller.isSettingsMenuOpen)
        .animation(.easeInOut(duration: 0.2), value: offlineManager.statusBanner)
        .statusBarHidden(!controller.showControls && !controller.isPiPActive)
    }

    private var playerSettingsSheet: some View {
        let activeReq = controller.activeRequest
        let currentDownload = activeReq.flatMap { offlineManager.activeDownload(for: $0.url) }
        let savedOffline = activeReq.flatMap { offlineManager.savedItem(for: $0.url) }
        let finderPink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)

        return VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Playback Settings")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    controller.setSettingsMenuOpen(false)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 28, height: 28)
                        .background(Color.white.opacity(0.1), in: Circle())
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("PLAYBACK SPEED")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.6))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(NativePlayerController.availableRates, id: \.self) { rate in
                            let selected = abs(controller.playbackRate - rate) < 0.01
                            Button {
                                controller.setPlaybackRate(rate)
                                controller.setSettingsMenuOpen(false)
                            } label: {
                                Text(formatRate(rate))
                                    .font(.footnote.weight(.bold).monospacedDigit())
                                    .foregroundStyle(selected ? .black : .white)
                                    .padding(.horizontal, 14)
                                    .frame(height: 34)
                                    .background(selected ? finderPink : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            Divider().overlay(Color.white.opacity(0.12))

            VStack(alignment: .leading, spacing: 8) {
                Text("HIGHLIGHTS & A-B LOOP")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.6))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if let markers = activeReq?.markers, !markers.isEmpty {
                            Button {
                                controller.toggleMomentsOnly()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "sparkles")
                                    Text("Moments (\(markers.count))")
                                }
                                .font(.caption.weight(.bold))
                                .foregroundStyle(controller.isMomentsOnly ? .black : .white)
                                .padding(.horizontal, 12)
                                .frame(height: 34)
                                .background(controller.isMomentsOnly ? finderPink : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            controller.setLoopPointA()
                        } label: {
                            Text(controller.loopA.map { "A: \(formatTime($0))" } ?? "Set A")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(controller.loopA != nil ? .black : .white)
                                .padding(.horizontal, 12)
                                .frame(height: 34)
                                .background(controller.loopA != nil ? finderPink : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)

                        Button {
                            controller.setLoopPointB()
                        } label: {
                            Text(controller.loopB.map { "B: \(formatTime($0))" } ?? "Set B")
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(controller.loopB != nil ? .black : .white)
                                .padding(.horizontal, 12)
                                .frame(height: 34)
                                .background(controller.loopB != nil ? finderPink : Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        }
                        .buttonStyle(.plain)

                        if controller.isMomentsOnly || controller.loopA != nil || controller.loopB != nil {
                            Button {
                                controller.clearABLoop()
                            } label: {
                                Text("Clear")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 12)
                                    .frame(height: 34)
                                    .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            if let req = activeReq {
                if !req.isLocalOfflineFile {
                    Button {
                        controller.grabCurrentFrameToPosts()
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "camera.viewfinder")
                            Text(controller.isGrabbingFrame ? "Saving Frame..." : "Grab Frame to Posts")
                            Spacer()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(controller.isGrabbingFrame)
                }

                Divider().overlay(Color.white.opacity(0.12))

                VStack(spacing: 6) {
                    if req.isLocalOfflineFile {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text("Playing Offline Copy")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.white)
                            Spacer()
                        }
                        .padding(.vertical, 6)
                    } else if let dl = currentDownload {
                        Button {
                            offlineManager.cancelDownload(for: dl.url)
                            controller.setSettingsMenuOpen(false)
                        } label: {
                            let pct = dl.expectedBytes > 0 ? " \(Int((dl.fractionCompleted * 100).rounded()))%" : ""
                            HStack(spacing: 10) {
                                Image(systemName: "xmark.circle")
                                Text("Cancel Offline Save\(pct)")
                                Spacer()
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(finderPink)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else if savedOffline != nil {
                        Button {
                            offlineManager.delete(for: req.url)
                            controller.setSettingsMenuOpen(false)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "trash")
                                Text("Remove Offline Copy")
                                Spacer()
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(finderPink)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            offlineManager.download(request: req)
                            controller.setSettingsMenuOpen(false)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "arrow.down.circle")
                                Text("Save Offline")
                                Spacer()
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    if !req.isLocalOfflineFile {
                        Button {
                            controller.setSettingsMenuOpen(false)
                            controller.close(resumeInWeb: true)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "safari")
                                Text("Play in Web Player")
                                Spacer()
                            }
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: 420)
        .background(Color(red: 22.0 / 255.0, green: 22.0 / 255.0, blue: 28.0 / 255.0).opacity(0.97), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.white.opacity(0.14), lineWidth: 1))
        .shadow(color: .black.opacity(0.55), radius: 22, y: 8)
    }

    private var topBar: some View {
        let activeReq = controller.activeRequest
        let currentDownload = activeReq.flatMap { offlineManager.activeDownload(for: $0.url) }
        let savedOffline = activeReq.flatMap { offlineManager.savedItem(for: $0.url) }

        return HStack(spacing: 8) {
            Button {
                controller.close(resumeInWeb: false)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .contentShape(Circle())
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(activeReq?.title ?? "Video")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if activeReq?.isLocalOfflineFile == true {
                    Label("Offline Copy", systemImage: "internaldrive")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                }
            }

            Spacer(minLength: 8)

            // Live offline download progress pill.
            if let dl = currentDownload {
                HStack(spacing: 5) {
                    ProgressView()
                        .scaleEffect(0.65)
                        .tint(.white)
                    Text(dl.expectedBytes > 0 ? "\(Int((dl.fractionCompleted * 100).rounded()))%" : Formatters.byteCount(dl.writtenBytes))
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(Color.black.opacity(0.55), in: Capsule())
            }

            Button {
                controller.setScreenLocked(true)
            } label: {
                Image(systemName: "lock.open")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }

            Button {
                controller.toggleMute()
            } label: {
                Image(systemName: controller.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(controller.isMuted ? Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0) : Color.white)
                    .frame(width: 34, height: 34)
                    .contentShape(Circle())
            }

            AirPlayRoutePickerView()
                .equatable()
                .frame(width: 34, height: 34)

            // Dedicated button -> opens stable YouTube-style settings sheet (immune to 0.25s time updates).
            Button {
                controller.setSettingsMenuOpen(!controller.isSettingsMenuOpen)
            } label: {
                HStack(spacing: 5) {
                    if abs(controller.playbackRate - 1.0) >= 0.01 {
                        Text(formatRate(controller.playbackRate))
                            .font(.caption.weight(.bold).monospacedDigit())
                    }
                    Image(systemName: savedOffline != nil ? "checkmark.circle.fill" : "gearshape")
                        .font(.system(size: 16, weight: .semibold))
                }
                .foregroundStyle(controller.isSettingsMenuOpen ? Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0) : .white)
                .padding(.horizontal, abs(controller.playbackRate - 1.0) >= 0.01 ? 10 : 8)
                .frame(height: 34)
                .background(
                    controller.isSettingsMenuOpen
                        ? Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0).opacity(0.22)
                        : Color.white.opacity(0.14),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var centerControls: some View {
        HStack(spacing: 48) {
            Button {
                controller.seek(by: -10, showBadge: true)
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(Color.black.opacity(0.42), in: Circle())
            }

            if !controller.isBuffering {
                Button {
                    controller.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(Color.black.opacity(0.55))
                            .frame(width: 66, height: 66)
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 28, weight: .bold))
                            .foregroundStyle(.white)
                            .offset(x: controller.isPlaying ? 0 : 2)
                    }
                }
            }

            Button {
                controller.seek(by: 10, showBadge: true)
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 50, height: 50)
                    .background(Color.black.opacity(0.42), in: Circle())
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                HStack(spacing: 3) {
                    Text(formatTime(controller.currentTime))
                        .foregroundStyle(.white)
                    Text("/")
                        .foregroundStyle(.white.opacity(0.55))
                    Text(formatTime(controller.duration))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .font(.caption.weight(.semibold).monospacedDigit())

                Spacer()

                if AVPictureInPictureController.isPictureInPictureSupported() {
                    Button {
                        controller.togglePictureInPicture()
                    } label: {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .opacity(controller.isPiPPossible ? 1.0 : 0.4)
                    }
                    .disabled(!controller.isPiPPossible)
                }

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
                markers: controller.activeRequest?.markers ?? [],
                sprite: controller.storyboardSprite,
                formatTime: formatTime,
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

struct FluidSeekRippleView: View {
    let feedback: String
    let forward: Bool
    let pulseID: Int
    let size: CGSize

    @State private var waveScale: CGFloat = 0.25
    @State private var waveOpacity: Double = 0.0
    @State private var activeChevron: Int = -1
    @State private var badgeScale: CGFloat = 0.92
    @State private var chevronWorkItems: [DispatchWorkItem] = []

    private let finderPink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)

    var body: some View {
        let halfWidth = max(128, size.width * 0.48)
        let arcDiameter = max(size.height * 1.18, halfWidth * 2.15)
        let waveDiameter = max(size.height * 0.92, halfWidth * 1.55)

        HStack(spacing: 0) {
            if forward { Spacer(minLength: 0) }

            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                finderPink.opacity(0.22),
                                Color.white.opacity(0.14),
                                Color.black.opacity(0.18)
                            ],
                            center: forward ? .trailing : .leading,
                            startRadius: 16,
                            endRadius: arcDiameter * 0.52
                        )
                    )
                    .frame(width: arcDiameter, height: arcDiameter)
                    .offset(x: forward ? halfWidth * 0.34 : -halfWidth * 0.34)

                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                finderPink.opacity(0.32),
                                Color.white.opacity(0.18),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: 4,
                            endRadius: waveDiameter * 0.5
                        )
                    )
                    .frame(width: waveDiameter, height: waveDiameter)
                    .scaleEffect(waveScale)
                    .opacity(waveOpacity)

                VStack(spacing: 7) {
                    HStack(spacing: 2) {
                        ForEach(0..<3, id: \.self) { idx in
                            let stepIndex = forward ? idx : (2 - idx)
                            let isLit = activeChevron == stepIndex
                            Image(systemName: forward ? "chevron.right" : "chevron.left")
                                .font(.system(size: 18, weight: .heavy))
                                .foregroundStyle(isLit ? finderPink : .white)
                                .opacity(isLit ? 1.0 : 0.38)
                                .scaleEffect(isLit ? 1.18 : 0.94)
                                .animation(.easeOut(duration: 0.16), value: activeChevron)
                        }
                    }

                    Text(forward ? "+\(feedback)" : "-\(feedback)")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.65), radius: 4, y: 1)
                        .scaleEffect(badgeScale)
                }
            }
            .frame(width: halfWidth, height: size.height)
            .clipped()

            if !forward { Spacer(minLength: 0) }
        }
        .ignoresSafeArea()
        .onAppear { triggerPulse() }
        .onChange(of: pulseID) { _ in triggerPulse() }
        .onDisappear { cancelChevronWork() }
    }

    private func cancelChevronWork() {
        chevronWorkItems.forEach { $0.cancel() }
        chevronWorkItems.removeAll()
    }

    private func triggerPulse() {
        cancelChevronWork()

        waveScale = 0.22
        waveOpacity = 0.85
        badgeScale = 1.12
        withAnimation(.easeOut(duration: 0.46)) {
            waveScale = 1.38
            waveOpacity = 0.0
        }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.72)) {
            badgeScale = 1.0
        }

        for step in 0..<3 {
            let item = DispatchWorkItem {
                activeChevron = step
            }
            chevronWorkItems.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(step) * 0.085, execute: item)
        }
        let reset = DispatchWorkItem {
            activeChevron = -1
        }
        chevronWorkItems.append(reset)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.38, execute: reset)
    }
}

struct ScrubProgressBar: View {
    let currentTime: Double
    let bufferedTime: Double
    let duration: Double
    let markers: [VideoTimelineMarker]
    var sprite: StoryboardSpriteData? = nil
    let formatTime: (Double) -> String
    let onScrubStart: () -> Void
    let onScrubChange: (Double) -> Void
    let onScrubEnd: (Double) -> Void

    @State private var isDragging = false
    @State private var scrubStartTime: Double = 0

    private let finderPink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)
    private let exposureColor = Color(red: 0.945, green: 0.725, blue: 0.98)
    private let underwearColor = Color(red: 0.533, green: 0.867, blue: 0.776)

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let safeDuration = duration > 0 ? duration : 1
            let progress = CGFloat(min(1, max(0, currentTime / safeDuration)))
            let buffered = CGFloat(min(1, max(0, bufferedTime / safeDuration)))
            let thumbSize: CGFloat = isDragging ? 18 : 12
            let trackHeight: CGFloat = isDragging ? 6 : 3.5
            let thumbX = max(0, min(width - thumbSize, (width * progress) - (thumbSize / 2)))
            let pillCenterX = min(max(34, width * progress), max(34, width - 34))

            ZStack(alignment: .leading) {
                if isDragging && duration > 0 {
                    if let tile = sprite?.tile(for: currentTime) {
                        let cardX = min(max(68, width * progress), max(68, width - 68))
                        VStack(spacing: 4) {
                            Image(uiImage: tile)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 128, height: 72)
                                .background(Color.black)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.white.opacity(0.28), lineWidth: 1))
                                .shadow(color: .black.opacity(0.65), radius: 8, y: 3)
                            Text(formatTime(currentTime))
                                .font(.caption2.weight(.bold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color.black.opacity(0.86), in: Capsule())
                        }
                        .position(x: cardX, y: -56)
                        .allowsHitTesting(false)
                    } else {
                        Text(formatTime(currentTime))
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.black.opacity(0.85), in: Capsule())
                            .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
                            .position(x: pillCenterX, y: -18)
                            .allowsHitTesting(false)
                    }
                }

                Capsule()
                    .fill(Color.white.opacity(0.26))
                    .frame(height: trackHeight)

                Capsule()
                    .fill(Color.white.opacity(0.48))
                    .frame(width: width * buffered, height: trackHeight)

                Capsule()
                    .fill(finderPink)
                    .frame(width: width * progress, height: trackHeight)

                if duration > 0 && !markers.isEmpty {
                    ForEach(Array(markers.enumerated()), id: \.offset) { _, marker in
                        let ratio = CGFloat(min(1, max(0, marker.time / safeDuration)))
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(marker.kind == "exposure" ? exposureColor : underwearColor)
                            .overlay(
                                RoundedRectangle(cornerRadius: 1.5)
                                    .stroke(Color.black.opacity(0.7), lineWidth: 0.75)
                            )
                            .frame(width: 3, height: isDragging ? 13 : 10)
                            .offset(x: max(0, min(width - 3, (width * ratio) - 1.5)))
                            .allowsHitTesting(false)
                    }
                }

                Circle()
                    .fill(finderPink)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(x: thumbX)
            }
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        if !isDragging {
                            isDragging = true
                            scrubStartTime = currentTime
                            onScrubStart()
                        }
                        let delta = (Double(value.translation.width) / Double(width)) * duration
                        let target = min(duration, max(0, scrubStartTime + delta))
                        onScrubChange(target)
                    }
                    .onEnded { value in
                        guard duration > 0 else {
                            isDragging = false
                            return
                        }
                        let delta = (Double(value.translation.width) / Double(width)) * duration
                        let target = min(duration, max(0, scrubStartTime + delta))
                        isDragging = false
                        onScrubEnd(target)
                    }
            )
            .animation(.easeOut(duration: 0.12), value: isDragging)
        }
    }
}

// MARK: - Offline Videos Browser View & Sheet

private enum VFVideoSortChip: String, CaseIterable, Identifiable {
    case recentlyAdded = "Recently Added"
    case favorites = "Favorites"
    case longest = "Longest"
    case shortest = "Shortest"
    case mostWatched = "Most Watched"

    var id: String { rawValue }
}

struct OfflineVideosListView: View {
    @ObservedObject var offlineManager: OfflineVideoManager
    let onPlayOffline: (OfflineVideoItem) -> Void

    @State private var confirmDeleteAll = false
    @State private var selectedChip: VFVideoSortChip = .recentlyAdded

    private var displayedItems: [OfflineVideoItem] {
        let list = offlineManager.items
        switch selectedChip {
        case .recentlyAdded:
            return list.sorted { $0.savedAt > $1.savedAt }
        case .favorites:
            return list.filter { $0.isFavorite == true }.sorted { $0.savedAt > $1.savedAt }
        case .longest:
            return list.sorted {
                let a = ($0.duration ?? -1) > 0 ? ($0.duration ?? -1) : -1
                let b = ($1.duration ?? -1) > 0 ? ($1.duration ?? -1) : -1
                return a != b ? a > b : $0.savedAt > $1.savedAt
            }
        case .shortest:
            return list.sorted {
                let a = ($0.duration ?? 0) > 0 ? ($0.duration ?? 0) : .greatestFiniteMagnitude
                let b = ($1.duration ?? 0) > 0 ? ($1.duration ?? 0) : .greatestFiniteMagnitude
                return a != b ? a < b : $0.savedAt > $1.savedAt
            }
        case .mostWatched:
            return list.sorted {
                let a = $0.watchCount ?? 0
                let b = $1.watchCount ?? 0
                return a != b ? a > b : $0.savedAt > $1.savedAt
            }
        }
    }

    private var sortChipsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(VFVideoSortChip.allCases) { chip in
                    let active = selectedChip == chip
                    Button {
                        selectedChip = chip
                    } label: {
                        Text(chip.rawValue)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                active
                                    ? Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)
                                    : Color.white.opacity(0.08),
                                in: Capsule()
                            )
                            .foregroundStyle(active ? Color.black : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
    }

    var body: some View {
        List {
            if !offlineManager.items.isEmpty {
                Section {
                    sortChipsBar
                }
            }
            if !offlineManager.activeDownloads.isEmpty {
                Section("Downloading") {
                    ForEach(Array(offlineManager.activeDownloads.values).sorted(by: { $0.title < $1.title }), id: \.url) { dl in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(dl.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Button(role: .destructive) {
                                    offlineManager.cancelDownload(for: dl.url)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            if dl.expectedBytes > 0 {
                                ProgressView(value: dl.fractionCompleted)
                                Text("\(Formatters.byteCount(dl.writtenBytes)) / \(Formatters.byteCount(dl.expectedBytes)) (\(Int((dl.fractionCompleted * 100).rounded()))%)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                ProgressView()
                                Text("Downloaded \(Formatters.byteCount(dl.writtenBytes))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section {
                if offlineManager.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text("No Offline Videos Yet")
                            .font(.subheadline.weight(.semibold))
                        Text("Open any video in the native player, tap the top-right menu, and choose Save Offline.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 20)
                } else {
                    ForEach(offlineManager.items) { item in
                        Button {
                            onPlayOffline(item)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "play.circle.fill")
                                    .font(.system(size: 28))
                                    .foregroundStyle(Color(red: 1.0, green: 0.22, blue: 0.34))

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    HStack(spacing: 8) {
                                        Text(Formatters.byteCount(item.fileSize))
                                        Text("·")
                                        Text(Formatters.shortDate(item.savedAt))
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }

                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                offlineManager.delete(item)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            } header: {
                Text("Saved on iPhone (\(offlineManager.items.count) · \(Formatters.byteCount(offlineManager.totalStorageBytes)))")
            }

            if !offlineManager.items.isEmpty {
                Section {
                    Button("Delete All Offline Videos", role: .destructive) {
                        confirmDeleteAll = true
                    }
                }
            }
        }
        .navigationTitle("Offline Videos")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Delete all \(offlineManager.items.count) offline videos?",
            isPresented: $confirmDeleteAll,
            titleVisibility: .visible
        ) {
            Button("Delete All (\(Formatters.byteCount(offlineManager.totalStorageBytes)))", role: .destructive) {
                offlineManager.deleteAll()
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct OfflineVideosSheet: View {
    @ObservedObject var offlineManager: OfflineVideoManager
    let onPlayOffline: (OfflineVideoItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            OfflineVideosListView(offlineManager: offlineManager) { item in
                dismiss()
                onPlayOffline(item)
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Minimalistic Video Finder Loading Animation

private struct MinimalPantiesShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 120.0
        let sy = rect.height / 132.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        p.move(to: pt(31, 46))
        p.addQuadCurve(to: pt(89, 46), control: pt(60, 53))
        p.addLine(to: pt(90, 54))
        p.addCurve(to: pt(63, 76), control1: pt(76, 58), control2: pt(67, 66))
        p.addQuadCurve(to: pt(57, 76), control: pt(60, 79))
        p.addCurve(to: pt(30, 54), control1: pt(53, 66), control2: pt(44, 58))
        p.closeSubpath()
        return p
    }
}

private struct MinimalBraShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 120.0
        let sy = rect.height / 132.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        p.move(to: pt(28, 56))
        p.addCurve(to: pt(57, 53), control1: pt(29, 41), control2: pt(44, 39))
        p.addLine(to: pt(63, 53))
        p.addCurve(to: pt(92, 56), control1: pt(76, 39), control2: pt(91, 41))
        p.addCurve(to: pt(63, 70), control1: pt(91, 74), control2: pt(75, 79))
        p.addLine(to: pt(57, 70))
        p.addCurve(to: pt(28, 56), control1: pt(45, 79), control2: pt(29, 74))
        p.closeSubpath()
        return p
    }
}

private struct MinimalDressShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 120.0
        let sy = rect.height / 132.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        p.move(to: pt(36, 30))
        p.addQuadCurve(to: pt(84, 30), control: pt(60, 36))
        p.addCurve(to: pt(96, 82), control1: pt(92, 44), control2: pt(99, 56))
        p.addQuadCurve(to: pt(24, 82), control: pt(60, 89))
        p.addCurve(to: pt(36, 30), control1: pt(21, 56), control2: pt(28, 44))
        p.closeSubpath()
        return p
    }
}

private struct MinimalHandsPair: View {
    let leftX: CGFloat
    let rightX: CGFloat
    let y: CGFloat
    var leftOffset: CGSize = .zero
    var rightOffset: CGSize = .zero

    var body: some View {
        let fill = Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0)
        let stroke = Color.white
        ZStack {
            // Left gripping hand
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: leftX, y: y - 4))
                    p.addCurve(to: CGPoint(x: leftX + 11, y: y - 2), control1: CGPoint(x: leftX + 2, y: y - 6), control2: CGPoint(x: leftX + 8, y: y - 5))
                    p.addLine(to: CGPoint(x: leftX + 12, y: y + 5))
                    p.addCurve(to: CGPoint(x: leftX, y: y + 4), control1: CGPoint(x: leftX + 9, y: y + 7), control2: CGPoint(x: leftX + 3, y: y + 7))
                    p.closeSubpath()
                }
                .fill(fill)
                Path { p in
                    p.move(to: CGPoint(x: leftX, y: y - 4))
                    p.addCurve(to: CGPoint(x: leftX + 11, y: y - 2), control1: CGPoint(x: leftX + 2, y: y - 6), control2: CGPoint(x: leftX + 8, y: y - 5))
                    p.addLine(to: CGPoint(x: leftX + 12, y: y + 5))
                    p.addCurve(to: CGPoint(x: leftX, y: y + 4), control1: CGPoint(x: leftX + 9, y: y + 7), control2: CGPoint(x: leftX + 3, y: y + 7))
                    p.closeSubpath()
                    p.move(to: CGPoint(x: leftX + 5, y: y - 3))
                    p.addLine(to: CGPoint(x: leftX + 10, y: y - 1))
                    p.move(to: CGPoint(x: leftX + 5, y: y + 0.5))
                    p.addLine(to: CGPoint(x: leftX + 10.5, y: y + 1.5))
                    p.move(to: CGPoint(x: leftX + 5, y: y + 4))
                    p.addLine(to: CGPoint(x: leftX + 10, y: y + 4))
                }
                .stroke(stroke, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
            .offset(leftOffset)

            // Right gripping hand
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: rightX, y: y - 4))
                    p.addCurve(to: CGPoint(x: rightX - 11, y: y - 2), control1: CGPoint(x: rightX - 2, y: y - 6), control2: CGPoint(x: rightX - 8, y: y - 5))
                    p.addLine(to: CGPoint(x: rightX - 12, y: y + 5))
                    p.addCurve(to: CGPoint(x: rightX, y: y + 4), control1: CGPoint(x: rightX - 9, y: y + 7), control2: CGPoint(x: rightX - 3, y: y + 7))
                    p.closeSubpath()
                }
                .fill(fill)
                Path { p in
                    p.move(to: CGPoint(x: rightX, y: y - 4))
                    p.addCurve(to: CGPoint(x: rightX - 11, y: y - 2), control1: CGPoint(x: rightX - 2, y: y - 6), control2: CGPoint(x: rightX - 8, y: y - 5))
                    p.addLine(to: CGPoint(x: rightX - 12, y: y + 5))
                    p.addCurve(to: CGPoint(x: rightX, y: y + 4), control1: CGPoint(x: rightX - 9, y: y + 7), control2: CGPoint(x: rightX - 3, y: y + 7))
                    p.closeSubpath()
                    p.move(to: CGPoint(x: rightX - 5, y: y - 3))
                    p.addLine(to: CGPoint(x: rightX - 10, y: y - 1))
                    p.move(to: CGPoint(x: rightX - 5, y: y + 0.5))
                    p.addLine(to: CGPoint(x: rightX - 10.5, y: y + 1.5))
                    p.move(to: CGPoint(x: rightX - 5, y: y + 4))
                    p.addLine(to: CGPoint(x: rightX - 10, y: y + 4))
                }
                .stroke(stroke, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
            }
            .offset(rightOffset)
        }
        .compositingGroup()
        .opacity(0.46)
    }
}

private struct MinimalTowelShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 120.0
        let sy = rect.height / 132.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }
        var p = Path()
        p.move(to: pt(36, 36))
        p.addQuadCurve(to: pt(84, 36), control: pt(60, 41))
        p.addCurve(to: pt(74, 58), control1: pt(82, 47), control2: pt(75, 53))
        p.addCurve(to: pt(86, 104), control1: pt(80, 67), control2: pt(87, 77))
        p.addQuadCurve(to: pt(58, 106), control: pt(72, 109))
        p.addLine(to: pt(56, 86))
        p.addLine(to: pt(54, 106))
        p.addQuadCurve(to: pt(34, 104), control: pt(43, 107))
        p.addCurve(to: pt(46, 58), control1: pt(33, 77), control2: pt(40, 67))
        p.addCurve(to: pt(36, 36), control1: pt(45, 53), control2: pt(38, 47))
        p.closeSubpath()
        return p
    }
}

private struct LoadingAnimationSettingsSection: View {
    @AppStorage(PantsPullLoadingView.LoadingVariant.prefKey) private var selectedRaw: Int = -1
    @AppStorage(PantsPullLoadingView.LoadingVariant.favsKey) private var favsCsv: String = ""
    @State private var previewVariant: PantsPullLoadingView.LoadingVariant = PantsPullLoadingView.LoadingVariant.preferredOrDefault()
    @State private var showFullPreview = false

    private let pink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)
    private let stageBg = Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)

    private var selectedPool: Set<Int> {
        PantsPullLoadingView.LoadingVariant.parseFavorites(favsCsv)
    }

    private var activeSummary: String {
        if selectedRaw == -2 && !selectedPool.isEmpty {
            return "Multi-Select (\(selectedPool.count))"
        }
        if selectedRaw >= 0, let v = PantsPullLoadingView.LoadingVariant(rawValue: selectedRaw) {
            return v.displayName
        }
        return "All (\(PantsPullLoadingView.LoadingVariant.allCases.count))"
    }

    private func stepPreview(_ delta: Int) {
        let all = PantsPullLoadingView.LoadingVariant.allCases
        guard let idx = all.firstIndex(of: previewVariant), !all.isEmpty else { return }
        previewVariant = all[(idx + delta + all.count) % all.count]
    }

    private func toggleInPool(_ variant: PantsPullLoadingView.LoadingVariant) {
        var next = selectedPool
        let adding = !next.contains(variant.rawValue)
        if adding { next.insert(variant.rawValue) }
        else { next.remove(variant.rawValue) }
        favsCsv = PantsPullLoadingView.LoadingVariant.encodeFavorites(next)
        if adding && !next.isEmpty {
            selectedRaw = -2
        } else if next.isEmpty && selectedRaw == -2 {
            selectedRaw = -1
        }
    }

    var body: some View {
        Section {
            NavigationLink {
                LoadingAnimationBrowserView()
            } label: {
                HStack(spacing: 10) {
                    Label("Choose & Multi-Select Animations", systemImage: "checklist")
                    Spacer()
                    Text(activeSummary)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(pink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(pink.opacity(0.15), in: Capsule())
                        .lineLimit(1)
                }
            }

            // 3-mode quick switcher
            HStack(spacing: 6) {
                modePill(title: "All (\(PantsPullLoadingView.LoadingVariant.allCases.count))", active: selectedRaw == -1) {
                    selectedRaw = -1
                }
                modePill(title: "Multi (\(selectedPool.count))", active: selectedRaw == -2) {
                    if selectedPool.isEmpty {
                        favsCsv = PantsPullLoadingView.LoadingVariant.encodeFavorites([previewVariant.rawValue])
                    }
                    selectedRaw = -2
                }
                modePill(title: "Single", active: selectedRaw >= 0) {
                    selectedRaw = previewVariant.rawValue
                }
            }
            .padding(.vertical, 2)

            VStack(spacing: 10) {
                ZStack(alignment: .top) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14)
                            .fill(stageBg)
                        RadialGradient(
                            colors: [pink.opacity(0.20), .clear],
                            center: .center,
                            startRadius: 6,
                            endRadius: 96
                        )
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(pink.opacity(0.32), lineWidth: 1)

                        PantsPullLoadingView(forcedVariant: previewVariant, previewMode: true)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 220)

                    HStack {
                        Text("\(previewVariant.category) \u{2022} \(previewVariant.isTall ? "Full-Body" : "Close-Up")")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.5), in: Capsule())

                        Spacer()

                        Button {
                            toggleInPool(previewVariant)
                        } label: {
                            Image(systemName: selectedPool.contains(previewVariant.rawValue) ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(selectedPool.contains(previewVariant.rawValue) ? pink : .white.opacity(0.78))
                                .frame(width: 32, height: 32)
                                .background(Color.black.opacity(0.48), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(8)
                }

                Text(previewVariant.displayName)
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)

                HStack(spacing: 8) {
                    Button { stepPreview(-1) } label: {
                        Image(systemName: "chevron.left").frame(width: 28, height: 28)
                    }
                    .buttonStyle(.bordered)

                    Button { stepPreview(1) } label: {
                        Image(systemName: "chevron.right").frame(width: 28, height: 28)
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button(selectedPool.contains(previewVariant.rawValue) ? "In Multi" : "+ Multi") {
                        toggleInPool(previewVariant)
                    }
                    .font(.caption.weight(.bold))
                    .buttonStyle(.borderedProminent)
                    .tint(selectedPool.contains(previewVariant.rawValue) ? pink : Color.white.opacity(0.2))

                    Button {
                        showFullPreview = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .frame(width: 26, height: 28)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("Loading Animation")
        } footer: {
            Text("Rotate all animations, multi-select a custom rotation pool, or lock a single animation.")
        }
        .onChange(of: selectedRaw) { newVal in
            if newVal >= 0, let picked = PantsPullLoadingView.LoadingVariant(rawValue: newVal) {
                previewVariant = picked
            }
        }
        .fullScreenCover(isPresented: $showFullPreview) {
            ZStack(alignment: .bottom) {
                PantsPullLoadingView(forcedVariant: previewVariant)
                VStack(spacing: 8) {
                    Text(previewVariant.displayName)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white)
                    Text("Tap anywhere to close preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.72))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.1), in: Capsule())
                }
                .padding(.bottom, 34)
            }
            .contentShape(Rectangle())
            .onTapGesture { showFullPreview = false }
        }
    }

    @ViewBuilder
    private func modePill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.bold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .foregroundStyle(active ? Color.black : Color.white.opacity(0.84))
                .background(active ? pink : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

private struct LoadingAnimationBrowserView: View {
    @AppStorage(PantsPullLoadingView.LoadingVariant.prefKey) private var selectedRaw: Int = -1
    @AppStorage(PantsPullLoadingView.LoadingVariant.favsKey) private var favsCsv: String = ""
    @AppStorage("vf_loading_animation_stars") private var starsCsv: String = ""
    @State private var previewVariant: PantsPullLoadingView.LoadingVariant = PantsPullLoadingView.LoadingVariant.preferredOrDefault()
    @State private var selectedCategory: String = "All"
    @State private var searchText: String = ""
    @State private var showFullPreview = false

    private let pink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)
    private let stageBg = Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)
    private let categories = ["All", "Main", "Favourites", "Selected", "Original", "Close-Ups", "Stage & Prank", "Restraint", "Humiliation"]
    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    private var selectedPool: Set<Int> {
        PantsPullLoadingView.LoadingVariant.parseFavorites(favsCsv)
    }

    private var starredPool: Set<Int> {
        PantsPullLoadingView.LoadingVariant.parseFavorites(starsCsv)
    }

    private var filteredVariants: [PantsPullLoadingView.LoadingVariant] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return PantsPullLoadingView.LoadingVariant.allCases.filter { item in
            if selectedCategory == "Main" && !item.isMainAnimation { return false }
            if selectedCategory == "Favourites" && !starredPool.contains(item.rawValue) { return false }
            if selectedCategory == "Selected" && !selectedPool.contains(item.rawValue) { return false }
            if !["All", "Main", "Favourites", "Selected"].contains(selectedCategory) && item.category != selectedCategory { return false }
            if !q.isEmpty && !item.displayName.lowercased().contains(q) && !item.category.lowercased().contains(q) { return false }
            return true
        }
    }

    private func toggleStar(_ variant: PantsPullLoadingView.LoadingVariant) {
        var next = starredPool
        if next.contains(variant.rawValue) { next.remove(variant.rawValue) }
        else { next.insert(variant.rawValue) }
        starsCsv = PantsPullLoadingView.LoadingVariant.encodeFavorites(next)
    }

    private func toggleInPool(_ variant: PantsPullLoadingView.LoadingVariant) {
        var next = selectedPool
        let adding = !next.contains(variant.rawValue)
        if adding { next.insert(variant.rawValue) }
        else { next.remove(variant.rawValue) }
        favsCsv = PantsPullLoadingView.LoadingVariant.encodeFavorites(next)
        if adding && !next.isEmpty {
            selectedRaw = -2
        } else if next.isEmpty && selectedRaw == -2 {
            selectedRaw = -1
        }
    }

    private func selectShown() {
        var next = selectedPool
        for item in filteredVariants { next.insert(item.rawValue) }
        favsCsv = PantsPullLoadingView.LoadingVariant.encodeFavorites(next)
        if !next.isEmpty { selectedRaw = -2 }
    }

    private func clearShown() {
        var next = selectedPool
        if selectedCategory == "All" && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            next.removeAll()
        } else {
            for item in filteredVariants { next.remove(item.rawValue) }
        }
        favsCsv = PantsPullLoadingView.LoadingVariant.encodeFavorites(next)
        if next.isEmpty && selectedRaw == -2 { selectedRaw = -1 }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(stageBg)
                    RadialGradient(colors: [pink.opacity(0.20), .clear], center: .center, startRadius: 6, endRadius: 100)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(pink.opacity(0.35), lineWidth: 1)

                    PantsPullLoadingView(forcedVariant: previewVariant, previewMode: true)
                        .scaleEffect(0.90)
                }
                .frame(height: 174)

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(previewVariant.displayName)
                            .font(.subheadline.weight(.bold))
                            .lineLimit(1)
                        Text("\(previewVariant.category) \u{2022} \(previewVariant.isTall ? "Full-Body" : "Close-Up")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()

                    Button {
                        toggleStar(previewVariant)
                    } label: {
                        Image(systemName: starredPool.contains(previewVariant.rawValue) ? "star.fill" : "star")
                            .foregroundStyle(starredPool.contains(previewVariant.rawValue) ? Color.yellow : .white)
                    }
                    .buttonStyle(.bordered)

                    Button {
                        toggleInPool(previewVariant)
                    } label: {
                        Image(systemName: selectedPool.contains(previewVariant.rawValue) ? "checkmark.circle.fill" : "plus.circle")
                            .foregroundStyle(selectedPool.contains(previewVariant.rawValue) ? pink : .white)
                    }
                    .buttonStyle(.bordered)

                    Button(selectedRaw == previewVariant.rawValue ? "Locked" : "Lock") {
                        selectedRaw = (selectedRaw == previewVariant.rawValue) ? -1 : previewVariant.rawValue
                    }
                    .font(.caption.weight(.bold))
                    .buttonStyle(.borderedProminent)
                    .tint(selectedRaw == previewVariant.rawValue ? pink : Color.white.opacity(0.2))

                    Button {
                        showFullPreview = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.bordered)
                }

                // Mode bar
                HStack(spacing: 6) {
                    browserModePill(title: "Rotate All", active: selectedRaw == -1) {
                        selectedRaw = -1
                    }
                    browserModePill(title: "Multi-Select (\(selectedPool.count))", active: selectedRaw == -2) {
                        if selectedPool.isEmpty {
                            favsCsv = PantsPullLoadingView.LoadingVariant.encodeFavorites([previewVariant.rawValue])
                        }
                        selectedRaw = -2
                    }
                    browserModePill(title: "Single", active: selectedRaw >= 0) {
                        selectedRaw = previewVariant.rawValue
                    }
                }

                // Search + bulk controls
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField("Search animations...", text: $searchText)
                            .font(.subheadline)
                            .autocorrectionDisabled()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))

                    Button("Select Shown") { selectShown() }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .disabled(filteredVariants.isEmpty)

                    Button("Clear") { clearShown() }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .disabled(selectedPool.isEmpty)
                }

                // Category filter pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(categories, id: \.self) { cat in
                            let isSelectedCat = selectedCategory == cat
                            let label: String = {
                                switch cat {
                                case "Main":
                                    return "Main (\(PantsPullLoadingView.LoadingVariant.allCases.filter { $0.isMainAnimation }.count))"
                                case "Favourites":
                                    return "Favourites (\(starredPool.count))"
                                case "Selected":
                                    return "Selected (\(selectedPool.count))"
                                default:
                                    return cat
                                }
                            }()
                            Button {
                                selectedCategory = cat
                            } label: {
                                Text(label)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                    .foregroundStyle(isSelectedCat ? Color.black : Color.white.opacity(0.84))
                                    .background(isSelectedCat ? pink : Color.white.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 10)

            Divider()

            ScrollView {
                if filteredVariants.isEmpty {
                    Text(selectedCategory == "Selected"
                         ? "No animations selected yet. Tap the circle on any card to build your rotation pool."
                         : (selectedCategory == "Favourites"
                            ? "No favourite animations yet. Tap the star on any card to add it to Favourites."
                            : "No matching animations."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(28)
                } else {
                    LazyVGrid(columns: columns, spacing: 10) {
                        ForEach(filteredVariants) { item in
                            let isInPool = selectedPool.contains(item.rawValue)
                            let isStarred = starredPool.contains(item.rawValue)
                            let isPreview = previewVariant == item
                            let isLocked = selectedRaw == item.rawValue

                            HStack(alignment: .center, spacing: 8) {
                                Button {
                                    previewVariant = item
                                    toggleInPool(item)
                                } label: {
                                    Image(systemName: isInPool ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 19, weight: .semibold))
                                        .foregroundStyle(isInPool ? pink : Color.white.opacity(0.45))
                                }
                                .buttonStyle(.plain)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(isLocked ? "Locked \u{2022} \(item.category)" : "\(item.category) \u{2022} \(item.isTall ? "Tall" : "Close")")
                                        .font(.caption2)
                                        .foregroundStyle(isLocked ? pink : .secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)

                                Button {
                                    previewVariant = item
                                    toggleStar(item)
                                } label: {
                                    Image(systemName: isStarred ? "star.fill" : "star")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(isStarred ? Color.yellow : Color.white.opacity(0.38))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 9)
                            .frame(maxWidth: .infinity, minHeight: 58, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 11)
                                    .fill(isInPool ? pink.opacity(0.16) : Color.white.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 11)
                                    .stroke(
                                        isLocked ? Color.white : (isInPool ? pink.opacity(0.75) : (isPreview ? Color.white.opacity(0.48) : Color.white.opacity(0.1))),
                                        lineWidth: (isPreview || isLocked) ? 1.4 : 1
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 11))
                            .onTapGesture {
                                previewVariant = item
                            }
                        }
                    }
                    .padding(14)
                }
            }
        }
        .navigationTitle("Loading Animations")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(isPresented: $showFullPreview) {
            ZStack(alignment: .bottom) {
                PantsPullLoadingView(forcedVariant: previewVariant)
                VStack(spacing: 8) {
                    Text(previewVariant.displayName)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white)
                    Text("Tap anywhere to close preview")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.72))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.1), in: Capsule())
                }
                .padding(.bottom, 34)
            }
            .contentShape(Rectangle())
            .onTapGesture { showFullPreview = false }
        }
    }

    @ViewBuilder
    private func browserModePill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.bold))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .foregroundStyle(active ? Color.black : Color.white.opacity(0.84))
                .background(active ? pink : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

private struct ExtraLoaderSceneView: View {
    let variant: PantsPullLoadingView.LoadingVariant
    let pulled: Bool
    let pink: Color

    private enum BasePose {
        case hipClose, bustClose, torsoClose, rearClose
        case standTall, hulaArmsTall, poleGripTall, armsUpTall, armsUpSpreadTall, armsCuffedCenterTall, behindBackTall, xFrameTall, tPoseSpreadTall, pilloryTall, kneelTall, kneelStocksTall, seatedTall, rearArchTall, limboTall
    }

    private enum GarmentKind {
        case halterTop, tubeTop, hoodieUnzip, curtain, overalls, skirtWind
        case shortsTallDrop, hulaSkirt, snagSkirt, swimDropTall, wrapWhipTall, stageCapeWhip, perchWrapDrop, poleBalanceSkirt
        case skirtTallLift, skirtLowLift, topTallLift, dressTallDrop, kneelDressDrop, blindfoldDressDrop, pulleyDressDrop, dressTallLift, peepShutter, catwalkStrapSnap, stuckRearStrip, poleWrapSlide, turntableWrapOpen, auctionSlipDrop, runwaySnagDress, boardSkirtPanties
        case dualStripTall, strappadoDualStrip, sashRipTall, sidePullPanties, corsetBurst, shirtRip
        case pasties, garterPeel, doubleYank, snipBikini, skirtRip, wedgie
        case pantiesDropClose, rearDoubleStrip
    }

    private enum PropKind {
        case audience, auctionPaddles, spotlight, pedestal, turntableBase, glassCage, glassCageTies, glassFront, stagePole, runway, stanchion
        case ringLight, liveHearts, xFrame, spreaderBar, overheadBar, gymPullUpBar, balanceBeam, centerPole, broomBar
        case pilloryFrame, lowStocks, chair, poolLadder, waterRipples, dunkTarget
        case subwayGrate, limboPole, pulleyRope, boardFrame, windowFrame, blindfoldLeash
        case cuffsBehind, strappadoRope, shibari, snagHook, curtainRod, heartStamp
        case spankPaddle, scissors
    }

    private enum SwayMode { case none, center, top }

    private struct SceneSpec {
        let base: BasePose
        let back: [PropKind]
        let garment: GarmentKind
        let front: [PropKind]
        let sway: SwayMode
    }

    private var spec: SceneSpec {
        switch variant {
        case .halterTop:        return .init(base: .bustClose,       back: [],                                       garment: .halterTop,        front: [],                           sway: .none)
        case .tubeTop:          return .init(base: .bustClose,       back: [],                                       garment: .tubeTop,          front: [],                           sway: .none)
        case .hoodieUnzip:      return .init(base: .bustClose,       back: [],                                       garment: .hoodieUnzip,      front: [],                           sway: .none)
        case .curtainYank:      return .init(base: .torsoClose,      back: [.curtainRod],                            garment: .curtain,          front: [],                           sway: .none)
        case .overallsUnclip:   return .init(base: .bustClose,       back: [],                                       garment: .overalls,         front: [],                           sway: .none)
        case .subwayWind:       return .init(base: .hipClose,        back: [.subwayGrate],                           garment: .skirtWind,        front: [],                           sway: .none)
        case .pullUpBar:        return .init(base: .armsUpTall,      back: [.overheadBar],                           garment: .shortsTallDrop,   front: [],                           sway: .top)
        case .hulaHoop:         return .init(base: .standTall,       back: [],                                       garment: .hulaSkirt,        front: [],                           sway: .center)
        case .snaggedSkirt:     return .init(base: .hipClose,        back: [.snagHook],                              garment: .snagSkirt,        front: [],                           sway: .none)
        case .poolLadder:       return .init(base: .armsUpTall,      back: [.poolLadder, .waterRipples],             garment: .swimDropTall,     front: [],                           sway: .none)
        case .spotlightCape:    return .init(base: .behindBackTall,  back: [.spotlight],                             garment: .wrapWhipTall,     front: [.audience],                  sway: .none)
        case .poleBalance:      return .init(base: .armsUpTall,      back: [.overheadBar],                           garment: .skirtTallLift,    front: [],                           sway: .center)
        case .limboLean:        return .init(base: .limboTall,       back: [.limboPole],                             garment: .topTallLift,      front: [],                           sway: .none)
        case .dunkPerch:        return .init(base: .kneelTall,       back: [.dunkTarget, .waterRipples],             garment: .wrapWhipTall,     front: [],                           sway: .none)
        case .spreaderCuffs:    return .init(base: .armsUpSpreadTall, back: [.overheadBar, .spreaderBar],            garment: .skirtTallLift,    front: [],                           sway: .top)
        case .stockadeTease:    return .init(base: .pilloryTall,      back: [],                                      garment: .skirtTallLift,    front: [.pilloryFrame],              sway: .none)
        case .shibariReveal:    return .init(base: .bustClose,        back: [.shibari],                              garment: .tubeTop,          front: [],                           sway: .none)
        case .poleCuffed:       return .init(base: .armsUpTall,      back: [.centerPole],                            garment: .dressTallLift,    front: [],                           sway: .center)
        case .blindfoldLeash:   return .init(base: .behindBackTall,  back: [.cuffsBehind],                           garment: .dressTallDrop,    front: [.blindfoldLeash],            sway: .center)
        case .kneelBound:       return .init(base: .kneelTall,       back: [.cuffsBehind],                           garment: .dressTallDrop,    front: [],                           sway: .none)
        case .peepBooth:        return .init(base: .standTall,       back: [.glassCage],                             garment: .peepShutter,      front: [.audience],                  sway: .none)
        case .catwalkSnap:      return .init(base: .standTall,       back: [.runway],                                garment: .dressTallDrop,    front: [.audience],                  sway: .center)
        case .stuckFrame:       return .init(base: .rearArchTall,    back: [.windowFrame],                           garment: .skirtTallLift,    front: [],                           sway: .none)
        case .poleSpinDrop:     return .init(base: .standTall,       back: [.centerPole],                            garment: .wrapWhipTall,     front: [],                           sway: .center)
        case .turntableDisplay: return .init(base: .behindBackTall,  back: [.spotlight, .pedestal],                  garment: .wrapWhipTall,     front: [.audience],                  sway: .center)
        case .pantiesSidePull:  return .init(base: .hipClose,        back: [],                                       garment: .sidePullPanties,  front: [],                           sway: .none)
        case .corsetBurst:      return .init(base: .torsoClose,      back: [],                                       garment: .corsetBurst,      front: [],                           sway: .none)
        case .shirtRip:         return .init(base: .bustClose,       back: [],                                       garment: .shirtRip,         front: [],                           sway: .none)
        case .pastiesPeel:      return .init(base: .bustClose,       back: [],                                       garment: .pasties,          front: [],                           sway: .none)
        case .garterPeel:       return .init(base: .hipClose,        back: [],                                       garment: .garterPeel,       front: [],                           sway: .none)
        case .spankBlush:       return .init(base: .rearClose,       back: [],                                       garment: .skirtWind,        front: [.spankPaddle],               sway: .none)
        case .auctionPedestal:  return .init(base: .behindBackTall,  back: [.spotlight, .pedestal, .cuffsBehind],    garment: .dressTallDrop,    front: [.audience, .auctionPaddles], sway: .none)
        case .glassCage:        return .init(base: .armsUpTall,      back: [.glassCage],                             garment: .wrapWhipTall,     front: [.audience],                  sway: .none)
        case .runwaySnag:       return .init(base: .standTall,       back: [.runway, .stanchion],                    garment: .wrapWhipTall,     front: [.audience],                  sway: .center)
        case .boardPantsing:    return .init(base: .armsUpTall,      back: [.boardFrame],                            garment: .shortsTallDrop,   front: [.audience],                  sway: .none)
        case .ringLightLive:    return .init(base: .behindBackTall,  back: [.ringLight, .cuffsBehind],               garment: .dualStripTall,    front: [.liveHearts],                sway: .none)
        case .stageStocks:      return .init(base: .kneelTall,       back: [.lowStocks],                             garment: .skirtTallLift,    front: [.audience],                  sway: .none)
        case .xFrameStrip:      return .init(base: .xFrameTall,      back: [.xFrame],                                garment: .dualStripTall,    front: [],                           sway: .none)
        case .doubleBarStar:    return .init(base: .tPoseSpreadTall, back: [.broomBar, .spreaderBar],                garment: .shortsTallDrop,   front: [],                           sway: .center)
        case .strappadoHoist:   return .init(base: .behindBackTall,  back: [.strappadoRope],                         garment: .dualStripTall,    front: [],                           sway: .top)
        case .chairTied:        return .init(base: .seatedTall,      back: [.chair],                                 garment: .dressTallLift,    front: [],                           sway: .none)
        case .pulleyDrop:       return .init(base: .armsUpTall,      back: [.pulleyRope],                            garment: .dressTallDrop,    front: [],                           sway: .top)
        case .modestySash:      return .init(base: .armsUpTall,      back: [.overheadBar],                           garment: .sashRipTall,      front: [],                           sway: .top)
        case .doubleYank:       return .init(base: .torsoClose,      back: [],                                       garment: .doubleYank,       front: [],                           sway: .none)
        case .scissorsSnip:     return .init(base: .hipClose,        back: [],                                       garment: .snipBikini,       front: [.scissors],                  sway: .none)
        case .skirtRipHalves:   return .init(base: .hipClose,        back: [],                                       garment: .skirtRip,         front: [],                           sway: .none)
        case .wedgieSnap:       return .init(base: .rearClose,       back: [],                                       garment: .wedgie,           front: [],                           sway: .none)
        case .heartStamp:       return .init(base: .hipClose,        back: [],                                       garment: .pantiesDropClose, front: [.heartStamp],                sway: .none)
        case .dressTuckPantsed: return .init(base: .rearClose,       back: [],                                       garment: .rearDoubleStrip,  front: [],                           sway: .none)
        default:                return .init(base: .hipClose,        back: [],                                       garment: .pantiesDropClose, front: [],                           sway: .none)
        }
    }

    var body: some View {
        let s = spec
        let swayDeg: Double = s.sway == .none ? 0 : (pulled ? 2.6 : -2.4)
        let swayAnchor: UnitPoint = s.sway == .top ? UnitPoint(x: 0.5, y: 0.05) : .center

        ZStack {
            ForEach(Array(s.back.enumerated()), id: \.offset) { _, prop in
                if prop != .shibari { propView(prop) }
            }

            ZStack {
                baseSilhouetteView(s.base)
                if s.back.contains(.shibari) {
                    propView(.shibari)
                }
                garmentView(s.garment)
            }
            .rotationEffect(.degrees(swayDeg), anchor: swayAnchor)

            ForEach(Array(s.front.enumerated()), id: \.offset) { _, prop in
                propView(prop)
            }
        }
    }

    @ViewBuilder
    private func fullBodyHeadAndBust(headY: CGFloat, bustY: CGFloat, nipR: CGFloat = 3.9) -> some View {
        Path { p in
            let hy = headY - 8
            p.move(to: CGPoint(x: 60, y: hy))
            p.addCurve(to: CGPoint(x: 50.4, y: hy + 11.5), control1: CGPoint(x: 52.4, y: hy), control2: CGPoint(x: 50.2, y: hy + 5))
            p.addCurve(to: CGPoint(x: 45, y: hy + 35), control1: CGPoint(x: 49.6, y: hy + 19.5), control2: CGPoint(x: 47, y: hy + 27))
            p.move(to: CGPoint(x: 60, y: hy))
            p.addCurve(to: CGPoint(x: 69.6, y: hy + 11.5), control1: CGPoint(x: 67.6, y: hy), control2: CGPoint(x: 69.8, y: hy + 5))
            p.addCurve(to: CGPoint(x: 75, y: hy + 35), control1: CGPoint(x: 70.4, y: hy + 19.5), control2: CGPoint(x: 73, y: hy + 27))
        }
        .stroke(Color.white, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))

        Path { p in
            p.move(to: CGPoint(x: 54.6, y: headY))
            p.addCurve(to: CGPoint(x: 65.4, y: headY), control1: CGPoint(x: 54.6, y: headY - 6.3), control2: CGPoint(x: 65.4, y: headY - 6.3))
            p.addCurve(to: CGPoint(x: 60, y: headY + 7.8), control1: CGPoint(x: 65.4, y: headY + 5), control2: CGPoint(x: 63, y: headY + 7.8))
            p.addCurve(to: CGPoint(x: 54.6, y: headY), control1: CGPoint(x: 57, y: headY + 7.8), control2: CGPoint(x: 54.6, y: headY + 5))
            p.closeSubpath()
        }
        .stroke(Color.white, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))

        Path { p in
            p.move(to: CGPoint(x: 45.5, y: bustY))
            p.addCurve(to: CGPoint(x: 59, y: bustY + 9.5), control1: CGPoint(x: 39, y: bustY + 12), control2: CGPoint(x: 50.5, y: bustY + 20.5))
            p.move(to: CGPoint(x: 74.5, y: bustY))
            p.addCurve(to: CGPoint(x: 61, y: bustY + 9.5), control1: CGPoint(x: 81, y: bustY + 12), control2: CGPoint(x: 69.5, y: bustY + 20.5))
        }
        .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))

        Circle().fill(pink).frame(width: nipR, height: nipR).position(x: 49.5, y: bustY + 10.8)
        Circle().fill(pink).frame(width: nipR, height: nipR).position(x: 70.5, y: bustY + 10.8)
    }

    @ViewBuilder
    private func vLineView(y: CGFloat) -> some View {
        Path { p in
            p.move(to: CGPoint(x: 51.5, y: y))
            p.addCurve(to: CGPoint(x: 58.2, y: y + 11), control1: CGPoint(x: 53.8, y: y + 4), control2: CGPoint(x: 56, y: y + 7.5))
            p.move(to: CGPoint(x: 68.5, y: y))
            p.addCurve(to: CGPoint(x: 61.8, y: y + 11), control1: CGPoint(x: 66.2, y: y + 4), control2: CGPoint(x: 64, y: y + 7.5))
            p.move(to: CGPoint(x: 60, y: y + 7))
            p.addLine(to: CGPoint(x: 60, y: y + 11))
            p.move(to: CGPoint(x: 58.2, y: y + 11))
            p.addQuadCurve(to: CGPoint(x: 61.8, y: y + 11), control: CGPoint(x: 60, y: y + 12.6))
        }
        .stroke(Color(white: 0.9), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
    }

    @ViewBuilder
    private func baseSilhouetteView(_ pose: BasePose) -> some View {
        Group {
            switch pose {
            case .hipClose:
                Path { p in
                    p.move(to: CGPoint(x: 40, y: 12))
                    p.addCurve(to: CGPoint(x: 30, y: 44), control1: CGPoint(x: 42, y: 24), control2: CGPoint(x: 38, y: 32))
                    p.addCurve(to: CGPoint(x: 30, y: 116), control1: CGPoint(x: 21, y: 56), control2: CGPoint(x: 22, y: 78))
                    p.move(to: CGPoint(x: 80, y: 12))
                    p.addCurve(to: CGPoint(x: 90, y: 44), control1: CGPoint(x: 78, y: 24), control2: CGPoint(x: 82, y: 32))
                    p.addCurve(to: CGPoint(x: 90, y: 116), control1: CGPoint(x: 99, y: 56), control2: CGPoint(x: 98, y: 78))
                    p.move(to: CGPoint(x: 45, y: 55))
                    p.addCurve(to: CGPoint(x: 57, y: 71), control1: CGPoint(x: 49, y: 61), control2: CGPoint(x: 54, y: 66))
                    p.move(to: CGPoint(x: 75, y: 55))
                    p.addCurve(to: CGPoint(x: 63, y: 71), control1: CGPoint(x: 71, y: 61), control2: CGPoint(x: 66, y: 66))
                    p.move(to: CGPoint(x: 57, y: 71))
                    p.addQuadCurve(to: CGPoint(x: 63, y: 71), control: CGPoint(x: 60, y: 73))
                    p.move(to: CGPoint(x: 57, y: 71))
                    p.addCurve(to: CGPoint(x: 50, y: 116), control1: CGPoint(x: 55, y: 86), control2: CGPoint(x: 52, y: 100))
                    p.move(to: CGPoint(x: 63, y: 71))
                    p.addCurve(to: CGPoint(x: 70, y: 116), control1: CGPoint(x: 65, y: 86), control2: CGPoint(x: 68, y: 100))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.3, lineCap: .round))
                Circle().fill(Color.white).frame(width: 2.8, height: 2.8).position(x: 60, y: 30)

            case .bustClose:
                Path { p in
                    p.move(to: CGPoint(x: 51, y: 10)); p.addLine(to: CGPoint(x: 50, y: 22))
                    p.addCurve(to: CGPoint(x: 22, y: 40), control1: CGPoint(x: 43, y: 26), control2: CGPoint(x: 28, y: 29))
                    p.addLine(to: CGPoint(x: 18, y: 76))
                    p.move(to: CGPoint(x: 69, y: 10)); p.addLine(to: CGPoint(x: 70, y: 22))
                    p.addCurve(to: CGPoint(x: 98, y: 40), control1: CGPoint(x: 77, y: 26), control2: CGPoint(x: 92, y: 29))
                    p.addLine(to: CGPoint(x: 102, y: 76))
                    p.move(to: CGPoint(x: 31, y: 67))
                    p.addCurve(to: CGPoint(x: 41, y: 88), control1: CGPoint(x: 36, y: 77), control2: CGPoint(x: 41, y: 83))
                    p.addCurve(to: CGPoint(x: 27, y: 119), control1: CGPoint(x: 39, y: 98), control2: CGPoint(x: 28, y: 106))
                    p.move(to: CGPoint(x: 89, y: 67))
                    p.addCurve(to: CGPoint(x: 79, y: 88), control1: CGPoint(x: 84, y: 77), control2: CGPoint(x: 79, y: 83))
                    p.addCurve(to: CGPoint(x: 93, y: 119), control1: CGPoint(x: 81, y: 98), control2: CGPoint(x: 92, y: 106))
                    p.move(to: CGPoint(x: 31, y: 44))
                    p.addCurve(to: CGPoint(x: 58, y: 66), control1: CGPoint(x: 22, y: 67), control2: CGPoint(x: 42, y: 82))
                    p.move(to: CGPoint(x: 89, y: 44))
                    p.addCurve(to: CGPoint(x: 62, y: 66), control1: CGPoint(x: 98, y: 67), control2: CGPoint(x: 78, y: 82))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.3, lineCap: .round))
                Circle().fill(pink).frame(width: 4.6, height: 4.6).position(x: 40.5, y: 64.5)
                Circle().fill(pink).frame(width: 4.6, height: 4.6).position(x: 79.5, y: 64.5)
                Circle().fill(Color.white).frame(width: 2.8, height: 2.8).position(x: 60, y: 91)

            case .torsoClose:
                Path { p in
                    p.move(to: CGPoint(x: 54, y: 4)); p.addLine(to: CGPoint(x: 53, y: 14))
                    p.addCurve(to: CGPoint(x: 34, y: 26), control1: CGPoint(x: 48, y: 18), control2: CGPoint(x: 39, y: 20))
                    p.addCurve(to: CGPoint(x: 31, y: 86), control1: CGPoint(x: 30, y: 35), control2: CGPoint(x: 30, y: 58))
                    p.move(to: CGPoint(x: 66, y: 4)); p.addLine(to: CGPoint(x: 67, y: 14))
                    p.addCurve(to: CGPoint(x: 86, y: 26), control1: CGPoint(x: 72, y: 18), control2: CGPoint(x: 81, y: 20))
                    p.addCurve(to: CGPoint(x: 89, y: 86), control1: CGPoint(x: 90, y: 35), control2: CGPoint(x: 90, y: 58))
                    p.move(to: CGPoint(x: 45, y: 53))
                    p.addCurve(to: CGPoint(x: 34, y: 92), control1: CGPoint(x: 40, y: 67), control2: CGPoint(x: 33, y: 76))
                    p.addCurve(to: CGPoint(x: 41, y: 128), control1: CGPoint(x: 35, y: 104), control2: CGPoint(x: 38, y: 115))
                    p.move(to: CGPoint(x: 75, y: 53))
                    p.addCurve(to: CGPoint(x: 86, y: 92), control1: CGPoint(x: 80, y: 67), control2: CGPoint(x: 87, y: 76))
                    p.addCurve(to: CGPoint(x: 79, y: 128), control1: CGPoint(x: 85, y: 104), control2: CGPoint(x: 82, y: 115))
                    p.move(to: CGPoint(x: 36, y: 37))
                    p.addCurve(to: CGPoint(x: 58, y: 47), control1: CGPoint(x: 34, y: 54), control2: CGPoint(x: 50, y: 59))
                    p.move(to: CGPoint(x: 84, y: 37))
                    p.addCurve(to: CGPoint(x: 62, y: 47), control1: CGPoint(x: 86, y: 54), control2: CGPoint(x: 70, y: 59))
                    p.move(to: CGPoint(x: 58, y: 94))
                    p.addCurve(to: CGPoint(x: 54, y: 128), control1: CGPoint(x: 57, y: 105), control2: CGPoint(x: 56, y: 116))
                    p.move(to: CGPoint(x: 62, y: 94))
                    p.addCurve(to: CGPoint(x: 66, y: 128), control1: CGPoint(x: 63, y: 105), control2: CGPoint(x: 64, y: 116))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                Circle().fill(pink).frame(width: 4.4, height: 4.4).position(x: 43.5, y: 48.5)
                Circle().fill(pink).frame(width: 4.4, height: 4.4).position(x: 76.5, y: 48.5)
                vLineView(y: 82)

            case .rearClose:
                Path { p in
                    p.move(to: CGPoint(x: 42, y: 12))
                    p.addCurve(to: CGPoint(x: 34, y: 46), control1: CGPoint(x: 44, y: 26), control2: CGPoint(x: 42, y: 35))
                    p.addCurve(to: CGPoint(x: 34, y: 118), control1: CGPoint(x: 23, y: 60), control2: CGPoint(x: 25, y: 82))
                    p.move(to: CGPoint(x: 78, y: 12))
                    p.addCurve(to: CGPoint(x: 86, y: 46), control1: CGPoint(x: 76, y: 26), control2: CGPoint(x: 78, y: 35))
                    p.addCurve(to: CGPoint(x: 86, y: 118), control1: CGPoint(x: 97, y: 60), control2: CGPoint(x: 95, y: 82))
                    p.move(to: CGPoint(x: 34, y: 62))
                    p.addCurve(to: CGPoint(x: 60, y: 72), control1: CGPoint(x: 36, y: 82), control2: CGPoint(x: 54, y: 87))
                    p.addCurve(to: CGPoint(x: 86, y: 62), control1: CGPoint(x: 66, y: 87), control2: CGPoint(x: 84, y: 82))
                    p.move(to: CGPoint(x: 60, y: 54)); p.addLine(to: CGPoint(x: 60, y: 76))
                    p.move(to: CGPoint(x: 58, y: 76))
                    p.addCurve(to: CGPoint(x: 51, y: 118), control1: CGPoint(x: 56, y: 90), control2: CGPoint(x: 53, y: 104))
                    p.move(to: CGPoint(x: 62, y: 76))
                    p.addCurve(to: CGPoint(x: 69, y: 118), control1: CGPoint(x: 64, y: 90), control2: CGPoint(x: 67, y: 104))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.3, lineCap: .round))

            case .standTall, .behindBackTall:
                fullBodyHeadAndBust(headY: 23, bustY: 42)
                Path { p in
                    if pose == .standTall {
                        p.move(to: CGPoint(x: 56.8, y: 30.8))
                        p.addCurve(to: CGPoint(x: 43.5, y: 38.5), control1: CGPoint(x: 54, y: 33.5), control2: CGPoint(x: 47, y: 35))
                        p.addCurve(to: CGPoint(x: 40, y: 72), control1: CGPoint(x: 40, y: 46), control2: CGPoint(x: 39, y: 58))
                        p.move(to: CGPoint(x: 63.2, y: 30.8))
                        p.addCurve(to: CGPoint(x: 76.5, y: 38.5), control1: CGPoint(x: 66, y: 33.5), control2: CGPoint(x: 73, y: 35))
                        p.addCurve(to: CGPoint(x: 80, y: 72), control1: CGPoint(x: 80, y: 46), control2: CGPoint(x: 81, y: 58))
                    } else {
                        p.move(to: CGPoint(x: 56.8, y: 30.8))
                        p.addCurve(to: CGPoint(x: 45.5, y: 39), control1: CGPoint(x: 54, y: 33.5), control2: CGPoint(x: 48, y: 35))
                        p.addCurve(to: CGPoint(x: 48.5, y: 60), control1: CGPoint(x: 43.5, y: 45), control2: CGPoint(x: 45, y: 53))
                        p.move(to: CGPoint(x: 63.2, y: 30.8))
                        p.addCurve(to: CGPoint(x: 74.5, y: 39), control1: CGPoint(x: 66, y: 33.5), control2: CGPoint(x: 72, y: 35))
                        p.addCurve(to: CGPoint(x: 71.5, y: 60), control1: CGPoint(x: 76.5, y: 45), control2: CGPoint(x: 75, y: 53))
                    }
                    p.move(to: CGPoint(x: 46, y: 41))
                    p.addCurve(to: CGPoint(x: 48.5, y: 67), control1: CGPoint(x: 46.5, y: 50), control2: CGPoint(x: 48, y: 59))
                    p.addCurve(to: CGPoint(x: 40.5, y: 84.5), control1: CGPoint(x: 44.5, y: 73), control2: CGPoint(x: 40.5, y: 78.5))
                    p.addCurve(to: CGPoint(x: 46.5, y: 118), control1: CGPoint(x: 40.5, y: 94), control2: CGPoint(x: 43, y: 106))
                    p.addCurve(to: CGPoint(x: 49, y: 149), control1: CGPoint(x: 45.8, y: 129), control2: CGPoint(x: 47.2, y: 139))
                    p.move(to: CGPoint(x: 74, y: 41))
                    p.addCurve(to: CGPoint(x: 71.5, y: 67), control1: CGPoint(x: 73.5, y: 50), control2: CGPoint(x: 72, y: 59))
                    p.addCurve(to: CGPoint(x: 79.5, y: 84.5), control1: CGPoint(x: 75.5, y: 73), control2: CGPoint(x: 79.5, y: 78.5))
                    p.addCurve(to: CGPoint(x: 73.5, y: 118), control1: CGPoint(x: 79.5, y: 94), control2: CGPoint(x: 77, y: 106))
                    p.addCurve(to: CGPoint(x: 71, y: 149), control1: CGPoint(x: 74.2, y: 129), control2: CGPoint(x: 72.8, y: 139))
                    p.move(to: CGPoint(x: 58.2, y: 88))
                    p.addCurve(to: CGPoint(x: 53.6, y: 149), control1: CGPoint(x: 56, y: 108), control2: CGPoint(x: 55.2, y: 130))
                    p.move(to: CGPoint(x: 61.8, y: 88))
                    p.addCurve(to: CGPoint(x: 66.4, y: 149), control1: CGPoint(x: 64, y: 108), control2: CGPoint(x: 64.8, y: 130))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 77)

            case .armsUpTall:
                fullBodyHeadAndBust(headY: 25, bustY: 42)
                Path { p in
                    p.move(to: CGPoint(x: 47, y: 16))
                    p.addCurve(to: CGPoint(x: 45, y: 38), control1: CGPoint(x: 45.5, y: 23), control2: CGPoint(x: 45, y: 31))
                    p.addCurve(to: CGPoint(x: 48.5, y: 66), control1: CGPoint(x: 45, y: 48), control2: CGPoint(x: 47.5, y: 58))
                    p.addCurve(to: CGPoint(x: 40.5, y: 83.5), control1: CGPoint(x: 44.5, y: 72), control2: CGPoint(x: 40.5, y: 77.5))
                    p.addCurve(to: CGPoint(x: 49, y: 144), control1: CGPoint(x: 40.5, y: 98), control2: CGPoint(x: 46, y: 124))
                    p.move(to: CGPoint(x: 73, y: 16))
                    p.addCurve(to: CGPoint(x: 75, y: 38), control1: CGPoint(x: 74.5, y: 23), control2: CGPoint(x: 75, y: 31))
                    p.addCurve(to: CGPoint(x: 71.5, y: 66), control1: CGPoint(x: 75, y: 48), control2: CGPoint(x: 72.5, y: 58))
                    p.addCurve(to: CGPoint(x: 79.5, y: 83.5), control1: CGPoint(x: 75.5, y: 72), control2: CGPoint(x: 79.5, y: 77.5))
                    p.addCurve(to: CGPoint(x: 71, y: 144), control1: CGPoint(x: 79.5, y: 98), control2: CGPoint(x: 74, y: 124))
                    p.move(to: CGPoint(x: 58.2, y: 87))
                    p.addCurve(to: CGPoint(x: 53.6, y: 144), control1: CGPoint(x: 56, y: 108), control2: CGPoint(x: 55, y: 128))
                    p.move(to: CGPoint(x: 61.8, y: 87))
                    p.addCurve(to: CGPoint(x: 66.4, y: 144), control1: CGPoint(x: 64, y: 108), control2: CGPoint(x: 65, y: 128))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 76)

            case .armsUpSpreadTall:
                fullBodyHeadAndBust(headY: 25, bustY: 42)
                Path { p in
                    p.move(to: CGPoint(x: 47, y: 14))
                    p.addCurve(to: CGPoint(x: 45, y: 38), control1: CGPoint(x: 45.5, y: 22), control2: CGPoint(x: 45, y: 31))
                    p.addCurve(to: CGPoint(x: 48.5, y: 66), control1: CGPoint(x: 45, y: 48), control2: CGPoint(x: 47.5, y: 58))
                    p.addCurve(to: CGPoint(x: 31, y: 145), control1: CGPoint(x: 40, y: 80), control2: CGPoint(x: 36, y: 112))
                    p.move(to: CGPoint(x: 73, y: 14))
                    p.addCurve(to: CGPoint(x: 75, y: 38), control1: CGPoint(x: 74.5, y: 22), control2: CGPoint(x: 75, y: 31))
                    p.addCurve(to: CGPoint(x: 71.5, y: 66), control1: CGPoint(x: 75, y: 48), control2: CGPoint(x: 72.5, y: 58))
                    p.addCurve(to: CGPoint(x: 89, y: 145), control1: CGPoint(x: 80, y: 80), control2: CGPoint(x: 84, y: 112))
                    p.move(to: CGPoint(x: 58.2, y: 87)); p.addLine(to: CGPoint(x: 40, y: 145))
                    p.move(to: CGPoint(x: 61.8, y: 87)); p.addLine(to: CGPoint(x: 80, y: 145))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 76)

            case .armsCuffedCenterTall:
                fullBodyHeadAndBust(headY: 26, bustY: 43)
                Path { p in
                    p.move(to: CGPoint(x: 56, y: 16))
                    p.addCurve(to: CGPoint(x: 45, y: 38), control1: CGPoint(x: 48, y: 22), control2: CGPoint(x: 45, y: 30))
                    p.addCurve(to: CGPoint(x: 48.5, y: 66), control1: CGPoint(x: 45, y: 48), control2: CGPoint(x: 47.5, y: 58))
                    p.addCurve(to: CGPoint(x: 40.5, y: 83.5), control1: CGPoint(x: 44.5, y: 72), control2: CGPoint(x: 40.5, y: 77.5))
                    p.addCurve(to: CGPoint(x: 49, y: 146), control1: CGPoint(x: 40.5, y: 98), control2: CGPoint(x: 46, y: 124))
                    p.move(to: CGPoint(x: 64, y: 16))
                    p.addCurve(to: CGPoint(x: 75, y: 38), control1: CGPoint(x: 72, y: 22), control2: CGPoint(x: 75, y: 30))
                    p.addCurve(to: CGPoint(x: 71.5, y: 66), control1: CGPoint(x: 75, y: 48), control2: CGPoint(x: 72.5, y: 58))
                    p.addCurve(to: CGPoint(x: 79.5, y: 83.5), control1: CGPoint(x: 75.5, y: 72), control2: CGPoint(x: 79.5, y: 77.5))
                    p.addCurve(to: CGPoint(x: 71, y: 146), control1: CGPoint(x: 79.5, y: 98), control2: CGPoint(x: 74, y: 124))
                    p.move(to: CGPoint(x: 58.2, y: 88))
                    p.addCurve(to: CGPoint(x: 53.6, y: 146), control1: CGPoint(x: 56, y: 108), control2: CGPoint(x: 55, y: 128))
                    p.move(to: CGPoint(x: 61.8, y: 88))
                    p.addCurve(to: CGPoint(x: 66.4, y: 146), control1: CGPoint(x: 64, y: 108), control2: CGPoint(x: 65, y: 128))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 77)

            case .xFrameTall:
                fullBodyHeadAndBust(headY: 24, bustY: 42)
                Path { p in
                    p.move(to: CGPoint(x: 57, y: 31.5))
                    p.addLine(to: CGPoint(x: 21, y: 19))
                    p.addLine(to: CGPoint(x: 44.5, y: 39.5))
                    p.addCurve(to: CGPoint(x: 48.5, y: 68), control1: CGPoint(x: 46, y: 49), control2: CGPoint(x: 48, y: 59))
                    p.addCurve(to: CGPoint(x: 25, y: 148), control1: CGPoint(x: 40, y: 80), control2: CGPoint(x: 34, y: 112))
                    p.move(to: CGPoint(x: 63, y: 31.5))
                    p.addLine(to: CGPoint(x: 99, y: 19))
                    p.addLine(to: CGPoint(x: 75.5, y: 39.5))
                    p.addCurve(to: CGPoint(x: 71.5, y: 68), control1: CGPoint(x: 74, y: 49), control2: CGPoint(x: 72, y: 59))
                    p.addCurve(to: CGPoint(x: 95, y: 148), control1: CGPoint(x: 80, y: 80), control2: CGPoint(x: 86, y: 112))
                    p.move(to: CGPoint(x: 58.2, y: 88)); p.addLine(to: CGPoint(x: 35, y: 148))
                    p.move(to: CGPoint(x: 61.8, y: 88)); p.addLine(to: CGPoint(x: 85, y: 148))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                vLineView(y: 77)

            case .tPoseSpreadTall:
                fullBodyHeadAndBust(headY: 23, bustY: 42.5)
                Path { p in
                    p.move(to: CGPoint(x: 57.2, y: 30.2)); p.addLine(to: CGPoint(x: 22, y: 35.4))
                    p.addLine(to: CGPoint(x: 22, y: 39.8)); p.addLine(to: CGPoint(x: 46, y: 41.2))
                    p.addCurve(to: CGPoint(x: 48.2, y: 69), control1: CGPoint(x: 46.8, y: 50), control2: CGPoint(x: 48, y: 60))
                    p.addCurve(to: CGPoint(x: 31, y: 146), control1: CGPoint(x: 40, y: 81), control2: CGPoint(x: 36, y: 112))
                    p.move(to: CGPoint(x: 62.8, y: 30.2)); p.addLine(to: CGPoint(x: 98, y: 35.4))
                    p.addLine(to: CGPoint(x: 98, y: 39.8)); p.addLine(to: CGPoint(x: 74, y: 41.2))
                    p.addCurve(to: CGPoint(x: 71.8, y: 69), control1: CGPoint(x: 73.2, y: 50), control2: CGPoint(x: 72, y: 60))
                    p.addCurve(to: CGPoint(x: 89, y: 146), control1: CGPoint(x: 80, y: 81), control2: CGPoint(x: 84, y: 112))
                    p.move(to: CGPoint(x: 58.2, y: 89)); p.addLine(to: CGPoint(x: 40, y: 146))
                    p.move(to: CGPoint(x: 61.8, y: 89)); p.addLine(to: CGPoint(x: 80, y: 146))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                vLineView(y: 78)

            case .pilloryTall:
                fullBodyHeadAndBust(headY: 31, bustY: 49)
                Path { p in
                    p.move(to: CGPoint(x: 38, y: 40))
                    p.addCurve(to: CGPoint(x: 48.5, y: 72), control1: CGPoint(x: 45, y: 48), control2: CGPoint(x: 48, y: 62))
                    p.addCurve(to: CGPoint(x: 48, y: 148), control1: CGPoint(x: 39.5, y: 84), control2: CGPoint(x: 42, y: 116))
                    p.move(to: CGPoint(x: 82, y: 40))
                    p.addCurve(to: CGPoint(x: 71.5, y: 72), control1: CGPoint(x: 75, y: 48), control2: CGPoint(x: 72, y: 62))
                    p.addCurve(to: CGPoint(x: 72, y: 148), control1: CGPoint(x: 80.5, y: 84), control2: CGPoint(x: 78, y: 116))
                    p.move(to: CGPoint(x: 58.2, y: 93)); p.addLine(to: CGPoint(x: 53.5, y: 148))
                    p.move(to: CGPoint(x: 61.8, y: 93)); p.addLine(to: CGPoint(x: 66.5, y: 148))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 82)

            case .kneelTall:
                fullBodyHeadAndBust(headY: 30, bustY: 49)
                Path { p in
                    p.move(to: CGPoint(x: 46.5, y: 48))
                    p.addCurve(to: CGPoint(x: 48.5, y: 74), control1: CGPoint(x: 47, y: 58), control2: CGPoint(x: 48, y: 66))
                    p.addCurve(to: CGPoint(x: 44, y: 134), control1: CGPoint(x: 39, y: 88), control2: CGPoint(x: 41, y: 116))
                    p.addQuadCurve(to: CGPoint(x: 56, y: 134), control: CGPoint(x: 50, y: 138))
                    p.move(to: CGPoint(x: 73.5, y: 48))
                    p.addCurve(to: CGPoint(x: 71.5, y: 74), control1: CGPoint(x: 73, y: 58), control2: CGPoint(x: 72, y: 66))
                    p.addCurve(to: CGPoint(x: 76, y: 134), control1: CGPoint(x: 81, y: 88), control2: CGPoint(x: 79, y: 116))
                    p.addQuadCurve(to: CGPoint(x: 64, y: 134), control: CGPoint(x: 70, y: 138))
                    p.move(to: CGPoint(x: 58.2, y: 95)); p.addLine(to: CGPoint(x: 56, y: 134))
                    p.move(to: CGPoint(x: 61.8, y: 95)); p.addLine(to: CGPoint(x: 64, y: 134))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 84)

            case .seatedTall:
                fullBodyHeadAndBust(headY: 24, bustY: 43)
                Path { p in
                    p.move(to: CGPoint(x: 46.5, y: 42))
                    p.addCurve(to: CGPoint(x: 48.5, y: 70), control1: CGPoint(x: 47, y: 52), control2: CGPoint(x: 48, y: 62))
                    p.addCurve(to: CGPoint(x: 38, y: 148), control1: CGPoint(x: 34, y: 83), control2: CGPoint(x: 36, y: 112))
                    p.move(to: CGPoint(x: 73.5, y: 42))
                    p.addCurve(to: CGPoint(x: 71.5, y: 70), control1: CGPoint(x: 73, y: 52), control2: CGPoint(x: 72, y: 62))
                    p.addCurve(to: CGPoint(x: 82, y: 148), control1: CGPoint(x: 86, y: 83), control2: CGPoint(x: 84, y: 112))
                    p.move(to: CGPoint(x: 58.2, y: 90)); p.addCurve(to: CGPoint(x: 45, y: 148), control1: CGPoint(x: 50, y: 96), control2: CGPoint(x: 46, y: 116))
                    p.move(to: CGPoint(x: 61.8, y: 90)); p.addCurve(to: CGPoint(x: 75, y: 148), control1: CGPoint(x: 70, y: 96), control2: CGPoint(x: 74, y: 116))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 79)

            case .rearArchTall:
                Path { p in
                    p.move(to: CGPoint(x: 48, y: 56))
                    p.addCurve(to: CGPoint(x: 39, y: 79), control1: CGPoint(x: 47, y: 64), control2: CGPoint(x: 40, y: 70))
                    p.addCurve(to: CGPoint(x: 46, y: 146), control1: CGPoint(x: 38, y: 92), control2: CGPoint(x: 42, y: 114))
                    p.move(to: CGPoint(x: 72, y: 56))
                    p.addCurve(to: CGPoint(x: 81, y: 79), control1: CGPoint(x: 73, y: 64), control2: CGPoint(x: 80, y: 70))
                    p.addCurve(to: CGPoint(x: 74, y: 146), control1: CGPoint(x: 82, y: 92), control2: CGPoint(x: 78, y: 114))
                    p.move(to: CGPoint(x: 39, y: 78))
                    p.addCurve(to: CGPoint(x: 60, y: 88), control1: CGPoint(x: 41, y: 97), control2: CGPoint(x: 55, y: 101))
                    p.addCurve(to: CGPoint(x: 81, y: 78), control1: CGPoint(x: 65, y: 101), control2: CGPoint(x: 79, y: 97))
                    p.move(to: CGPoint(x: 60, y: 56)); p.addLine(to: CGPoint(x: 60, y: 91))
                    p.move(to: CGPoint(x: 58, y: 91)); p.addLine(to: CGPoint(x: 52, y: 146))
                    p.move(to: CGPoint(x: 62, y: 91)); p.addLine(to: CGPoint(x: 68, y: 146))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))

            case .poleGripTall:
                fullBodyHeadAndBust(headY: 24, bustY: 42)
                Path { p in
                    p.move(to: CGPoint(x: 56.8, y: 31.8))
                    p.addCurve(to: CGPoint(x: 49, y: 23), control1: CGPoint(x: 52, y: 33.5), control2: CGPoint(x: 48, y: 31))
                    p.addLine(to: CGPoint(x: 57, y: 16))
                    p.move(to: CGPoint(x: 63.2, y: 31.8))
                    p.addCurve(to: CGPoint(x: 84, y: 45), control1: CGPoint(x: 69, y: 34), control2: CGPoint(x: 77, y: 37))
                    p.addLine(to: CGPoint(x: 73.5, y: 41))
                    p.move(to: CGPoint(x: 46, y: 41))
                    p.addCurve(to: CGPoint(x: 48.5, y: 67), control1: CGPoint(x: 46.5, y: 50), control2: CGPoint(x: 48, y: 59))
                    p.addCurve(to: CGPoint(x: 40, y: 86), control1: CGPoint(x: 43.5, y: 73), control2: CGPoint(x: 39.5, y: 79))
                    p.addCurve(to: CGPoint(x: 49.5, y: 148), control1: CGPoint(x: 41, y: 102), control2: CGPoint(x: 47, y: 128))
                    p.move(to: CGPoint(x: 74, y: 41))
                    p.addCurve(to: CGPoint(x: 71.5, y: 67), control1: CGPoint(x: 73.5, y: 50), control2: CGPoint(x: 72, y: 59))
                    p.addCurve(to: CGPoint(x: 80, y: 86), control1: CGPoint(x: 76.5, y: 73), control2: CGPoint(x: 80.5, y: 79))
                    p.addCurve(to: CGPoint(x: 70.5, y: 148), control1: CGPoint(x: 79, y: 102), control2: CGPoint(x: 73, y: 128))
                    p.move(to: CGPoint(x: 58.2, y: 88)); p.addLine(to: CGPoint(x: 53.8, y: 148))
                    p.move(to: CGPoint(x: 61.8, y: 88)); p.addLine(to: CGPoint(x: 66.2, y: 148))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                vLineView(y: 77)

            case .kneelStocksTall:
                fullBodyHeadAndBust(headY: 36, bustY: 53)
                Path { p in
                    p.move(to: CGPoint(x: 36, y: 49))
                    p.addCurve(to: CGPoint(x: 48.5, y: 76), control1: CGPoint(x: 43, y: 55), control2: CGPoint(x: 48, y: 66))
                    p.addCurve(to: CGPoint(x: 44, y: 135), control1: CGPoint(x: 39, y: 90), control2: CGPoint(x: 41, y: 118))
                    p.addQuadCurve(to: CGPoint(x: 56, y: 135), control: CGPoint(x: 50, y: 139))
                    p.move(to: CGPoint(x: 84, y: 49))
                    p.addCurve(to: CGPoint(x: 71.5, y: 76), control1: CGPoint(x: 77, y: 55), control2: CGPoint(x: 72, y: 66))
                    p.addCurve(to: CGPoint(x: 76, y: 135), control1: CGPoint(x: 81, y: 90), control2: CGPoint(x: 79, y: 118))
                    p.addQuadCurve(to: CGPoint(x: 64, y: 135), control: CGPoint(x: 70, y: 139))
                    p.move(to: CGPoint(x: 58.2, y: 97)); p.addLine(to: CGPoint(x: 56, y: 135))
                    p.move(to: CGPoint(x: 61.8, y: 97)); p.addLine(to: CGPoint(x: 64, y: 135))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                vLineView(y: 86)

            case .hulaArmsTall:
                fullBodyHeadAndBust(headY: 23, bustY: 42)
                Path { p in
                    p.move(to: CGPoint(x: 56.8, y: 30.8)); p.addLine(to: CGPoint(x: 40, y: 33)); p.addLine(to: CGPoint(x: 31, y: 24))
                    p.addLine(to: CGPoint(x: 45, y: 38))
                    p.addCurve(to: CGPoint(x: 48.5, y: 67), control1: CGPoint(x: 46.5, y: 48), control2: CGPoint(x: 48, y: 58))
                    p.addCurve(to: CGPoint(x: 40.5, y: 84.5), control1: CGPoint(x: 44.5, y: 73), control2: CGPoint(x: 40.5, y: 78.5))
                    p.addCurve(to: CGPoint(x: 49, y: 149), control1: CGPoint(x: 40.5, y: 100), control2: CGPoint(x: 46, y: 128))
                    p.move(to: CGPoint(x: 63.2, y: 30.8)); p.addLine(to: CGPoint(x: 80, y: 33)); p.addLine(to: CGPoint(x: 89, y: 24))
                    p.addLine(to: CGPoint(x: 75, y: 38))
                    p.addCurve(to: CGPoint(x: 71.5, y: 67), control1: CGPoint(x: 73.5, y: 48), control2: CGPoint(x: 72, y: 58))
                    p.addCurve(to: CGPoint(x: 79.5, y: 84.5), control1: CGPoint(x: 75.5, y: 73), control2: CGPoint(x: 79.5, y: 78.5))
                    p.addCurve(to: CGPoint(x: 71, y: 149), control1: CGPoint(x: 79.5, y: 100), control2: CGPoint(x: 74, y: 128))
                    p.move(to: CGPoint(x: 58.2, y: 88)); p.addCurve(to: CGPoint(x: 53.6, y: 149), control1: CGPoint(x: 56, y: 108), control2: CGPoint(x: 55.2, y: 130))
                    p.move(to: CGPoint(x: 61.8, y: 88)); p.addCurve(to: CGPoint(x: 66.4, y: 149), control1: CGPoint(x: 64, y: 108), control2: CGPoint(x: 64.8, y: 130))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                vLineView(y: 77)

            case .limboTall:
                fullBodyHeadAndBust(headY: 50, bustY: 61)
                Path { p in
                    p.move(to: CGPoint(x: 54, y: 57)); p.addLine(to: CGPoint(x: 31, y: 69)); p.addLine(to: CGPoint(x: 45, y: 64))
                    p.addCurve(to: CGPoint(x: 48, y: 81), control1: CGPoint(x: 46, y: 70), control2: CGPoint(x: 47.2, y: 76))
                    p.addCurve(to: CGPoint(x: 49, y: 148), control1: CGPoint(x: 40, y: 94), control2: CGPoint(x: 45, y: 122))
                    p.move(to: CGPoint(x: 66, y: 57)); p.addLine(to: CGPoint(x: 89, y: 69)); p.addLine(to: CGPoint(x: 75, y: 64))
                    p.addCurve(to: CGPoint(x: 72, y: 81), control1: CGPoint(x: 74, y: 70), control2: CGPoint(x: 72.8, y: 76))
                    p.addCurve(to: CGPoint(x: 71, y: 148), control1: CGPoint(x: 80, y: 94), control2: CGPoint(x: 75, y: 122))
                    p.move(to: CGPoint(x: 58.2, y: 103)); p.addLine(to: CGPoint(x: 53.6, y: 148))
                    p.move(to: CGPoint(x: 61.8, y: 103)); p.addLine(to: CGPoint(x: 66.4, y: 148))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                vLineView(y: 92)
            }
        }
        .compositingGroup()
        .opacity(0.46)
    }

    @ViewBuilder
    private func garmentView(_ kind: GarmentKind) -> some View {
        switch kind {
        case .halterTop:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 43, y: 41)); p.addQuadCurve(to: CGPoint(x: 51, y: 15), control: CGPoint(x: 47, y: 26))
                    p.move(to: CGPoint(x: 77, y: 41)); p.addQuadCurve(to: CGPoint(x: 69, y: 15), control: CGPoint(x: 73, y: 26))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
                .offset(y: pulled ? -5 : 0)

                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 26, y: 73)); p.addLine(to: CGPoint(x: 43, y: 41)); p.addLine(to: CGPoint(x: 58, y: 72))
                        p.addQuadCurve(to: CGPoint(x: 26, y: 73), control: CGPoint(x: 42, y: 78)); p.closeSubpath()
                        p.move(to: CGPoint(x: 94, y: 73)); p.addLine(to: CGPoint(x: 77, y: 41)); p.addLine(to: CGPoint(x: 62, y: 72))
                        p.addQuadCurve(to: CGPoint(x: 94, y: 73), control: CGPoint(x: 78, y: 78)); p.closeSubpath()
                    }
                    .fill(pink.opacity(0.28))
                    .overlay(
                        Path { p in
                            p.move(to: CGPoint(x: 26, y: 73)); p.addLine(to: CGPoint(x: 43, y: 41)); p.addLine(to: CGPoint(x: 58, y: 72))
                            p.addQuadCurve(to: CGPoint(x: 26, y: 73), control: CGPoint(x: 42, y: 78)); p.closeSubpath()
                            p.move(to: CGPoint(x: 94, y: 73)); p.addLine(to: CGPoint(x: 77, y: 41)); p.addLine(to: CGPoint(x: 62, y: 72))
                            p.addQuadCurve(to: CGPoint(x: 94, y: 73), control: CGPoint(x: 78, y: 78)); p.closeSubpath()
                        }
                        .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                    )
                    Path { p in p.move(to: CGPoint(x: 26, y: 73)); p.addQuadCurve(to: CGPoint(x: 94, y: 73), control: CGPoint(x: 60, y: 79)) }
                        .stroke(Color.white.opacity(0.72), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    Circle().fill(Color.white).frame(width: 4, height: 4).position(x: 60, y: 73)
                }
                .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.60 : 1.0)
                .offset(y: pulled ? 27 : 0)

                MinimalHandsPair(
                    leftX: 16, rightX: 104, y: 72,
                    leftOffset: CGSize(width: pulled ? -15 : 0, height: 0),
                    rightOffset: CGSize(width: pulled ? 15 : 0, height: 0)
                )
            }

        case .tubeTop:
            ZStack {
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 29, y: 44)); p.addQuadCurve(to: CGPoint(x: 91, y: 44), control: CGPoint(x: 60, y: 49))
                        p.addCurve(to: CGPoint(x: 85, y: 78), control1: CGPoint(x: 95, y: 57), control2: CGPoint(x: 93, y: 69))
                        p.addQuadCurve(to: CGPoint(x: 35, y: 78), control: CGPoint(x: 60, y: 83))
                        p.addCurve(to: CGPoint(x: 29, y: 44), control1: CGPoint(x: 27, y: 69), control2: CGPoint(x: 25, y: 57))
                        p.closeSubpath()
                    }
                    .fill(pink.opacity(0.28))
                    .overlay(
                        Path { p in
                            p.move(to: CGPoint(x: 29, y: 44)); p.addQuadCurve(to: CGPoint(x: 91, y: 44), control: CGPoint(x: 60, y: 49))
                            p.addCurve(to: CGPoint(x: 85, y: 78), control1: CGPoint(x: 95, y: 57), control2: CGPoint(x: 93, y: 69))
                            p.addQuadCurve(to: CGPoint(x: 35, y: 78), control: CGPoint(x: 60, y: 83))
                            p.addCurve(to: CGPoint(x: 29, y: 44), control1: CGPoint(x: 27, y: 69), control2: CGPoint(x: 25, y: 57))
                            p.closeSubpath()
                        }
                        .stroke(pink, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                    )
                    Path { p in
                        p.move(to: CGPoint(x: 30, y: 49)); p.addQuadCurve(to: CGPoint(x: 90, y: 49), control: CGPoint(x: 60, y: 54))
                    }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
                }
                .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.50 : 1.0)
                .offset(y: pulled ? 27 : 0)

                MinimalHandsPair(
                    leftX: 21, rightX: 99, y: 45,
                    leftOffset: CGSize(width: 0, height: pulled ? 30 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? 30 : 0)
                )
            }

        case .hoodieUnzip:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 48, y: 23)); p.addQuadCurve(to: CGPoint(x: 25, y: 38), control: CGPoint(x: 34, y: 27))
                    p.addLine(to: CGPoint(x: 22, y: 79)); p.addQuadCurve(to: CGPoint(x: 58.5, y: 80), control: CGPoint(x: 40, y: 82))
                    p.addLine(to: CGPoint(x: 58.5, y: 28)); p.addQuadCurve(to: CGPoint(x: 48, y: 23), control: CGPoint(x: 53, y: 26)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 48, y: 23)); p.addQuadCurve(to: CGPoint(x: 25, y: 38), control: CGPoint(x: 34, y: 27))
                        p.addLine(to: CGPoint(x: 22, y: 79)); p.addQuadCurve(to: CGPoint(x: 58.5, y: 80), control: CGPoint(x: 40, y: 82))
                        p.addLine(to: CGPoint(x: 58.5, y: 28)); p.addQuadCurve(to: CGPoint(x: 48, y: 23), control: CGPoint(x: 53, y: 26)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .offset(x: pulled ? -20 : 0, y: pulled ? 4 : 0)
                .rotationEffect(.degrees(pulled ? -12 : 0))
                .opacity(pulled ? 0.34 : 1.0)

                Path { p in
                    p.move(to: CGPoint(x: 72, y: 23)); p.addQuadCurve(to: CGPoint(x: 95, y: 38), control: CGPoint(x: 86, y: 27))
                    p.addLine(to: CGPoint(x: 98, y: 79)); p.addQuadCurve(to: CGPoint(x: 61.5, y: 80), control: CGPoint(x: 80, y: 82))
                    p.addLine(to: CGPoint(x: 61.5, y: 28)); p.addQuadCurve(to: CGPoint(x: 72, y: 23), control: CGPoint(x: 67, y: 26)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 72, y: 23)); p.addQuadCurve(to: CGPoint(x: 95, y: 38), control: CGPoint(x: 86, y: 27))
                        p.addLine(to: CGPoint(x: 98, y: 79)); p.addQuadCurve(to: CGPoint(x: 61.5, y: 80), control: CGPoint(x: 80, y: 82))
                        p.addLine(to: CGPoint(x: 61.5, y: 28)); p.addQuadCurve(to: CGPoint(x: 72, y: 23), control: CGPoint(x: 67, y: 26)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .offset(x: pulled ? 20 : 0, y: pulled ? 4 : 0)
                .rotationEffect(.degrees(pulled ? 12 : 0))
                .opacity(pulled ? 0.34 : 1.0)

                RoundedRectangle(cornerRadius: 2.2).fill(pink).overlay(RoundedRectangle(cornerRadius: 2.2).stroke(Color.white, lineWidth: 1.2))
                    .frame(width: 5.6, height: 8).position(x: 60, y: pulled ? 74 : 42)
            }

        case .shirtRip, .corsetBurst, .skirtRip:
            let isSkirt = (kind == .skirtRip)
            let topY: CGFloat = isSkirt ? 42 : (kind == .corsetBurst ? 39 : 28)
            let botY: CGFloat = isSkirt ? 84 : (kind == .corsetBurst ? 86 : 80)
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: isSkirt ? 33 : 26, y: topY))
                    p.addLine(to: CGPoint(x: 59, y: topY + 3))
                    p.addLine(to: CGPoint(x: 56.5, y: (topY + botY) * 0.5))
                    p.addLine(to: CGPoint(x: 59.5, y: botY))
                    p.addLine(to: CGPoint(x: isSkirt ? 24 : 25, y: botY - 2))
                    p.closeSubpath()
                }
                .fill(pink.opacity(0.28))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: isSkirt ? 33 : 26, y: topY))
                        p.addLine(to: CGPoint(x: 59, y: topY + 3))
                        p.addLine(to: CGPoint(x: 56.5, y: (topY + botY) * 0.5))
                        p.addLine(to: CGPoint(x: 59.5, y: botY))
                        p.addLine(to: CGPoint(x: isSkirt ? 24 : 25, y: botY - 2))
                        p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .offset(x: pulled ? -20 : 0, y: pulled ? 4 : 0)
                .rotationEffect(.degrees(pulled ? -13 : 0))
                .opacity(pulled ? 0.34 : 1.0)

                Path { p in
                    p.move(to: CGPoint(x: isSkirt ? 87 : 94, y: topY))
                    p.addLine(to: CGPoint(x: 61, y: topY + 3))
                    p.addLine(to: CGPoint(x: 63.5, y: (topY + botY) * 0.5))
                    p.addLine(to: CGPoint(x: 60.5, y: botY))
                    p.addLine(to: CGPoint(x: isSkirt ? 96 : 95, y: botY - 2))
                    p.closeSubpath()
                }
                .fill(pink.opacity(0.28))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: isSkirt ? 87 : 94, y: topY))
                        p.addLine(to: CGPoint(x: 61, y: topY + 3))
                        p.addLine(to: CGPoint(x: 63.5, y: (topY + botY) * 0.5))
                        p.addLine(to: CGPoint(x: 60.5, y: botY))
                        p.addLine(to: CGPoint(x: isSkirt ? 96 : 95, y: botY - 2))
                        p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .offset(x: pulled ? 20 : 0, y: pulled ? 4 : 0)
                .rotationEffect(.degrees(pulled ? 13 : 0))
                .opacity(pulled ? 0.34 : 1.0)

                if kind == .corsetBurst {
                    Path { p in
                        p.move(to: CGPoint(x: 55, y: 46)); p.addLine(to: CGPoint(x: 65, y: 53))
                        p.move(to: CGPoint(x: 65, y: 46)); p.addLine(to: CGPoint(x: 55, y: 53))
                        p.move(to: CGPoint(x: 55, y: 60)); p.addLine(to: CGPoint(x: 65, y: 67))
                        p.move(to: CGPoint(x: 65, y: 60)); p.addLine(to: CGPoint(x: 55, y: 67))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    .scaleEffect(x: pulled ? 1.7 : 1.0, y: 1.0)
                    .opacity(pulled ? 0.25 : 0.9)
                }

                MinimalHandsPair(
                    leftX: isSkirt ? 19 : 23, rightX: isSkirt ? 101 : 97, y: (topY + botY) * 0.48,
                    leftOffset: CGSize(width: pulled ? -16 : 0, height: 0),
                    rightOffset: CGSize(width: pulled ? 16 : 0, height: 0)
                )
            }

        case .curtain:
            ZStack {
                ZStack {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(pink.opacity(0.34))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(pink, lineWidth: 2.4))
                        .frame(width: 86, height: 108)
                        .position(x: 61, y: 68)
                    ForEach([24.0, 44.0, 64.0, 84.0, 100.0], id: \.self) { cx in
                        Circle().stroke(Color.white, lineWidth: 1.3).frame(width: 4.6, height: 4.6).position(x: cx, y: 12)
                    }
                }
                .scaleEffect(x: pulled ? 0.22 : 1.0, y: 1.0, anchor: UnitPoint(x: 104.0 / 120.0, y: 12.0 / 132.0))
            }

        case .overalls:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 38, y: 82)); p.addQuadCurve(to: CGPoint(x: 82, y: 82), control: CGPoint(x: 60, y: 86))
                    p.addLine(to: CGPoint(x: 94, y: 120)); p.addLine(to: CGPoint(x: 26, y: 120)); p.closeSubpath()
                }
                .fill(pink.opacity(0.22))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 38, y: 82)); p.addQuadCurve(to: CGPoint(x: 82, y: 82), control: CGPoint(x: 60, y: 86))
                        p.addLine(to: CGPoint(x: 94, y: 120)); p.addLine(to: CGPoint(x: 26, y: 120)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.3, lineJoin: .round))
                )
                Path { p in
                    p.move(to: CGPoint(x: 42, y: 22)); p.addLine(to: CGPoint(x: 40, y: 44))
                    p.move(to: CGPoint(x: 78, y: 22)); p.addLine(to: CGPoint(x: 80, y: 44))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
                .offset(y: pulled ? -6 : 0)

                Path { p in
                    p.move(to: CGPoint(x: 33, y: 45)); p.addQuadCurve(to: CGPoint(x: 87, y: 45), control: CGPoint(x: 60, y: 49))
                    p.addLine(to: CGPoint(x: 82, y: 82)); p.addQuadCurve(to: CGPoint(x: 38, y: 82), control: CGPoint(x: 60, y: 86)); p.closeSubpath()
                }
                .fill(pink.opacity(0.28))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 33, y: 45)); p.addQuadCurve(to: CGPoint(x: 87, y: 45), control: CGPoint(x: 60, y: 49))
                        p.addLine(to: CGPoint(x: 82, y: 82)); p.addQuadCurve(to: CGPoint(x: 38, y: 82), control: CGPoint(x: 60, y: 86)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: 1.0, y: pulled ? -0.58 : 1.0, anchor: UnitPoint(x: 0.5, y: 82.0 / 132.0))

                MinimalHandsPair(
                    leftX: 25, rightX: 95, y: 45,
                    leftOffset: CGSize(width: pulled ? -14 : 0, height: 0),
                    rightOffset: CGSize(width: pulled ? 14 : 0, height: 0)
                )
            }

        case .skirtWind, .skirtTallLift, .skirtLowLift, .dressTallLift, .topTallLift:
            let topY: CGFloat = (kind == .dressTallLift) ? 42 : (kind == .topTallLift ? 58 : (kind == .skirtWind ? 42 : (kind == .skirtLowLift ? 75 : 68)))
            let botY: CGFloat = (kind == .topTallLift) ? 82 : (kind == .skirtWind ? 86 : (kind == .skirtLowLift ? 110 : 104))
            Path { p in
                p.move(to: CGPoint(x: 44, y: topY)); p.addQuadCurve(to: CGPoint(x: 76, y: topY), control: CGPoint(x: 60, y: topY + 4))
                p.addLine(to: CGPoint(x: 84, y: botY)); p.addQuadCurve(to: CGPoint(x: 36, y: botY), control: CGPoint(x: 60, y: botY + 6)); p.closeSubpath()
            }
            .fill(pink.opacity(0.26))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 44, y: topY)); p.addQuadCurve(to: CGPoint(x: 76, y: topY), control: CGPoint(x: 60, y: topY + 4))
                    p.addLine(to: CGPoint(x: 84, y: botY)); p.addQuadCurve(to: CGPoint(x: 36, y: botY), control: CGPoint(x: 60, y: botY + 6)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            )
            .scaleEffect(x: pulled ? 0.94 : 1.0, y: pulled ? 0.48 : 1.0, anchor: .top)
            .offset(y: pulled ? -10 : 0)

        case .shortsTallDrop:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 44, y: 74)); p.addQuadCurve(to: CGPoint(x: 76, y: 74), control: CGPoint(x: 60, y: 79))
                    p.addLine(to: CGPoint(x: 80, y: 100)); p.addLine(to: CGPoint(x: 64, y: 100)); p.addLine(to: CGPoint(x: 60, y: 90))
                    p.addLine(to: CGPoint(x: 56, y: 100)); p.addLine(to: CGPoint(x: 40, y: 100)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 44, y: 74)); p.addQuadCurve(to: CGPoint(x: 76, y: 74), control: CGPoint(x: 60, y: 79))
                        p.addLine(to: CGPoint(x: 80, y: 100)); p.addLine(to: CGPoint(x: 64, y: 100)); p.addLine(to: CGPoint(x: 60, y: 90))
                        p.addLine(to: CGPoint(x: 56, y: 100)); p.addLine(to: CGPoint(x: 40, y: 100)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                Path { p in p.move(to: CGPoint(x: 45, y: 78)); p.addQuadCurve(to: CGPoint(x: 75, y: 78), control: CGPoint(x: 60, y: 82)) }
                    .stroke(Color.white.opacity(0.72), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            }
            .scaleEffect(x: pulled ? 1.06 : 1.0, y: pulled ? 0.52 : 1.0)
            .offset(y: pulled ? 33 : 0)

        case .swimDropTall, .snipBikini:
            let y0: CGFloat = (kind == .swimDropTall) ? 76 : 50
            Path { p in
                p.move(to: CGPoint(x: 40, y: y0)); p.addQuadCurve(to: CGPoint(x: 80, y: y0), control: CGPoint(x: 60, y: y0 + 6))
                p.addCurve(to: CGPoint(x: 60, y: y0 + 24), control1: CGPoint(x: 72, y: y0 + 11), control2: CGPoint(x: 65, y: y0 + 18))
                p.addCurve(to: CGPoint(x: 40, y: y0), control1: CGPoint(x: 55, y: y0 + 18), control2: CGPoint(x: 48, y: y0 + 11))
                p.closeSubpath()
            }
            .fill(pink.opacity(0.28))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 40, y: y0)); p.addQuadCurve(to: CGPoint(x: 80, y: y0), control: CGPoint(x: 60, y: y0 + 6))
                    p.addCurve(to: CGPoint(x: 60, y: y0 + 24), control1: CGPoint(x: 72, y: y0 + 11), control2: CGPoint(x: 65, y: y0 + 18))
                    p.addCurve(to: CGPoint(x: 40, y: y0), control1: CGPoint(x: 55, y: y0 + 18), control2: CGPoint(x: 48, y: y0 + 11))
                    p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            )
            .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.58 : 1.0)
            .offset(y: pulled ? 32 : 0)

        case .kneelDressDrop:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 45, y: 49)); p.addQuadCurve(to: CGPoint(x: 75, y: 49), control: CGPoint(x: 60, y: 53.5))
                    p.addCurve(to: CGPoint(x: 72, y: 74), control1: CGPoint(x: 77, y: 61), control2: CGPoint(x: 74, y: 68))
                    p.addCurve(to: CGPoint(x: 80, y: 112), control1: CGPoint(x: 78, y: 82), control2: CGPoint(x: 82, y: 92))
                    p.addQuadCurve(to: CGPoint(x: 40, y: 112), control: CGPoint(x: 60, y: 118))
                    p.addCurve(to: CGPoint(x: 48, y: 74), control1: CGPoint(x: 38, y: 92), control2: CGPoint(x: 42, y: 82))
                    p.addCurve(to: CGPoint(x: 45, y: 49), control1: CGPoint(x: 46, y: 68), control2: CGPoint(x: 43, y: 61))
                    p.closeSubpath()
                }
                .fill(pink.opacity(0.27))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 45, y: 49)); p.addQuadCurve(to: CGPoint(x: 75, y: 49), control: CGPoint(x: 60, y: 53.5))
                        p.addCurve(to: CGPoint(x: 72, y: 74), control1: CGPoint(x: 77, y: 61), control2: CGPoint(x: 74, y: 68))
                        p.addCurve(to: CGPoint(x: 80, y: 112), control1: CGPoint(x: 78, y: 82), control2: CGPoint(x: 82, y: 92))
                        p.addQuadCurve(to: CGPoint(x: 40, y: 112), control: CGPoint(x: 60, y: 118))
                        p.addCurve(to: CGPoint(x: 48, y: 74), control1: CGPoint(x: 38, y: 92), control2: CGPoint(x: 42, y: 82))
                        p.addCurve(to: CGPoint(x: 45, y: 49), control1: CGPoint(x: 46, y: 68), control2: CGPoint(x: 43, y: 61))
                        p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.52 : 1.0)
                .offset(y: pulled ? 32 : 0)

                MinimalHandsPair(
                    leftX: 30, rightX: 90, y: 64,
                    leftOffset: CGSize(width: 0, height: pulled ? 30 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? 30 : 0)
                )
            }

        case .blindfoldDressDrop, .pulleyDressDrop, .dressTallDrop:
            ZStack {
                if kind == .blindfoldDressDrop {
                    RoundedRectangle(cornerRadius: 2).fill(pink).frame(width: 13, height: 4.4).position(x: 60, y: 22.7)
                    Path { p in
                        p.move(to: CGPoint(x: 54.8, y: 31.2)); p.addQuadCurve(to: CGPoint(x: 65.2, y: 31.2), control: CGPoint(x: 60, y: 33.8))
                        p.move(to: CGPoint(x: 62, y: 34.2)); p.addQuadCurve(to: CGPoint(x: 112, y: 45), control: CGPoint(x: 84, y: 39))
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                } else if kind == .pulleyDressDrop {
                    Path { p in
                        p.move(to: CGPoint(x: 60, y: 11)); p.addLine(to: CGPoint(x: 47, y: 16))
                        p.move(to: CGPoint(x: 60, y: 11)); p.addLine(to: CGPoint(x: 73, y: 16))
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                    RoundedRectangle(cornerRadius: 1.6).fill(pink.opacity(0.6)).frame(width: 7, height: 3.8).position(x: 47, y: 16.4)
                    RoundedRectangle(cornerRadius: 1.6).fill(pink.opacity(0.6)).frame(width: 7, height: 3.8).position(x: 73, y: 16.4)
                }

                Path { p in
                    p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 46))
                    p.addCurve(to: CGPoint(x: 72, y: 68), control1: CGPoint(x: 77, y: 54), control2: CGPoint(x: 74, y: 62))
                    p.addCurve(to: CGPoint(x: 80, y: 108), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 82, y: 86))
                    p.addQuadCurve(to: CGPoint(x: 40, y: 108), control: CGPoint(x: 60, y: 114))
                    p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 86), control2: CGPoint(x: 42, y: 76))
                    p.addCurve(to: CGPoint(x: 45, y: 42), control1: CGPoint(x: 46, y: 62), control2: CGPoint(x: 43, y: 54))
                    p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 46))
                        p.addCurve(to: CGPoint(x: 72, y: 68), control1: CGPoint(x: 77, y: 54), control2: CGPoint(x: 74, y: 62))
                        p.addCurve(to: CGPoint(x: 80, y: 108), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 82, y: 86))
                        p.addQuadCurve(to: CGPoint(x: 40, y: 108), control: CGPoint(x: 60, y: 114))
                        p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 86), control2: CGPoint(x: 42, y: 76))
                        p.addCurve(to: CGPoint(x: 45, y: 42), control1: CGPoint(x: 46, y: 62), control2: CGPoint(x: 43, y: 54))
                        p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.52 : 1.0)
                .offset(y: pulled ? 34 : 0)

                MinimalHandsPair(
                    leftX: 30, rightX: 90, y: 58,
                    leftOffset: CGSize(width: 0, height: pulled ? 30 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? 30 : 0)
                )
            }


        case .pantiesDropClose:
            MinimalPantiesShape()
                .fill(pink.opacity(0.26))
                .overlay(MinimalPantiesShape().stroke(pink, style: StrokeStyle(lineWidth: 2.6, lineJoin: .round)))
                .scaleEffect(x: pulled ? 1.07 : 1.0, y: pulled ? 0.54 : 1.0)
                .offset(y: pulled ? 30 : 0)

        case .garterPeel:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 28, y: 46)); p.addQuadCurve(to: CGPoint(x: 92, y: 46), control: CGPoint(x: 60, y: 53))
                    p.move(to: CGPoint(x: 38, y: 49)); p.addLine(to: CGPoint(x: 36, y: 66))
                    p.move(to: CGPoint(x: 82, y: 49)); p.addLine(to: CGPoint(x: 84, y: 66))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 28, y: 70)); p.addQuadCurve(to: CGPoint(x: 54, y: 70), control: CGPoint(x: 41, y: 73))
                    p.addLine(to: CGPoint(x: 50, y: 116)); p.addLine(to: CGPoint(x: 31, y: 116)); p.closeSubpath()
                    p.move(to: CGPoint(x: 66, y: 70)); p.addQuadCurve(to: CGPoint(x: 92, y: 70), control: CGPoint(x: 79, y: 73))
                    p.addLine(to: CGPoint(x: 89, y: 116)); p.addLine(to: CGPoint(x: 70, y: 116)); p.closeSubpath()
                }
                .fill(pink.opacity(0.24))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 28, y: 70)); p.addQuadCurve(to: CGPoint(x: 54, y: 70), control: CGPoint(x: 41, y: 73))
                        p.addLine(to: CGPoint(x: 50, y: 116)); p.addLine(to: CGPoint(x: 31, y: 116)); p.closeSubpath()
                        p.move(to: CGPoint(x: 66, y: 70)); p.addQuadCurve(to: CGPoint(x: 92, y: 70), control: CGPoint(x: 79, y: 73))
                        p.addLine(to: CGPoint(x: 89, y: 116)); p.addLine(to: CGPoint(x: 70, y: 116)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineJoin: .round))
                )
                .scaleEffect(y: pulled ? 0.62 : 1.0)
                .offset(y: pulled ? 26 : 0)
            }

        case .hulaSkirt:
            ZStack {
                Ellipse().stroke(pink.opacity(0.45), lineWidth: 2.2).frame(width: 72, height: 13).position(x: 60, y: 76)
                Path { p in
                    p.move(to: CGPoint(x: 44, y: 74)); p.addQuadCurve(to: CGPoint(x: 76, y: 74), control: CGPoint(x: 60, y: 79))
                    p.addLine(to: CGPoint(x: 83, y: 105)); p.addQuadCurve(to: CGPoint(x: 37, y: 105), control: CGPoint(x: 60, y: 111)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 44, y: 74)); p.addQuadCurve(to: CGPoint(x: 76, y: 74), control: CGPoint(x: 60, y: 79))
                        p.addLine(to: CGPoint(x: 83, y: 105)); p.addQuadCurve(to: CGPoint(x: 37, y: 105), control: CGPoint(x: 60, y: 111)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.3, lineJoin: .round))
                )
                Path { p in
                    p.move(to: CGPoint(x: 24, y: 76)); p.addQuadCurve(to: CGPoint(x: 96, y: 76), control: CGPoint(x: 60, y: 85))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
            }
            .rotationEffect(.degrees(pulled ? 8 : -5))
            .offset(y: pulled ? 35 : 0)

        case .snagSkirt:
            Path { p in
                p.move(to: CGPoint(x: 32, y: 43)); p.addQuadCurve(to: CGPoint(x: 88, y: 43), control: CGPoint(x: 60, y: 48))
                p.addLine(to: CGPoint(x: 95, y: 83)); p.addQuadCurve(to: CGPoint(x: 25, y: 83), control: CGPoint(x: 60, y: 90)); p.closeSubpath()
            }
            .fill(pink.opacity(0.28))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 32, y: 43)); p.addQuadCurve(to: CGPoint(x: 88, y: 43), control: CGPoint(x: 60, y: 48))
                    p.addLine(to: CGPoint(x: 95, y: 83)); p.addQuadCurve(to: CGPoint(x: 25, y: 83), control: CGPoint(x: 60, y: 90)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
            )
            .scaleEffect(x: pulled ? 0.78 : 1.0, y: 1.0, anchor: UnitPoint(x: 92.0 / 120.0, y: 62.0 / 132.0))
            .offset(x: pulled ? 24 : 0, y: pulled ? 4 : 0)
            .rotationEffect(.degrees(pulled ? 10 : 0))
            .opacity(pulled ? 0.30 : 1.0)

        case .stageCapeWhip:
            Path { p in
                p.move(to: CGPoint(x: 52, y: 33)); p.addQuadCurve(to: CGPoint(x: 68, y: 33), control: CGPoint(x: 60, y: 36))
                p.addLine(to: CGPoint(x: 79, y: 41)); p.addLine(to: CGPoint(x: 86, y: 112))
                p.addQuadCurve(to: CGPoint(x: 34, y: 112), control: CGPoint(x: 60, y: 118))
                p.addLine(to: CGPoint(x: 41, y: 41)); p.closeSubpath()
            }
            .fill(pink.opacity(0.32))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 52, y: 33)); p.addQuadCurve(to: CGPoint(x: 68, y: 33), control: CGPoint(x: 60, y: 36))
                    p.addLine(to: CGPoint(x: 79, y: 41)); p.addLine(to: CGPoint(x: 86, y: 112))
                    p.addQuadCurve(to: CGPoint(x: 34, y: 112), control: CGPoint(x: 60, y: 118))
                    p.addLine(to: CGPoint(x: 41, y: 41)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            )
            .offset(x: pulled ? 38 : 0, y: pulled ? 8 : 0)
            .rotationEffect(.degrees(pulled ? 14 : 0))
            .opacity(pulled ? 0.24 : 1.0)

        case .perchWrapDrop:
            Path { p in
                p.move(to: CGPoint(x: 42, y: 47)); p.addQuadCurve(to: CGPoint(x: 78, y: 47), control: CGPoint(x: 60, y: 52))
                p.addLine(to: CGPoint(x: 84, y: 108)); p.addQuadCurve(to: CGPoint(x: 36, y: 108), control: CGPoint(x: 60, y: 114)); p.closeSubpath()
            }
            .fill(pink.opacity(0.30))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 42, y: 47)); p.addQuadCurve(to: CGPoint(x: 78, y: 47), control: CGPoint(x: 60, y: 52))
                    p.addLine(to: CGPoint(x: 84, y: 108)); p.addQuadCurve(to: CGPoint(x: 36, y: 108), control: CGPoint(x: 60, y: 114)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            )
            .scaleEffect(x: pulled ? 1.06 : 1.0, y: pulled ? 0.50 : 1.0)
            .offset(y: pulled ? 34 : 0)

        case .poleBalanceSkirt:
            ZStack {
                Path { p in p.move(to: CGPoint(x: 14, y: 15)); p.addLine(to: CGPoint(x: 106, y: 15)) }
                    .stroke(Color.white.opacity(0.66), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                Circle().fill(pink).frame(width: 6.4, height: 6.4).position(x: 14, y: 15)
                Circle().fill(pink).frame(width: 6.4, height: 6.4).position(x: 106, y: 15)
                Path { p in
                    p.move(to: CGPoint(x: 44, y: 68)); p.addQuadCurve(to: CGPoint(x: 76, y: 68), control: CGPoint(x: 60, y: 73))
                    p.addLine(to: CGPoint(x: 84, y: 104)); p.addQuadCurve(to: CGPoint(x: 36, y: 104), control: CGPoint(x: 60, y: 110)); p.closeSubpath()
                }
                .fill(pink.opacity(0.27))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 44, y: 68)); p.addQuadCurve(to: CGPoint(x: 76, y: 68), control: CGPoint(x: 60, y: 73))
                        p.addLine(to: CGPoint(x: 84, y: 104)); p.addQuadCurve(to: CGPoint(x: 36, y: 104), control: CGPoint(x: 60, y: 110)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 0.94 : 1.0, y: pulled ? 0.45 : 1.0, anchor: .top)
                .offset(y: pulled ? -10 : 0)
                MinimalHandsPair(
                    leftX: 28, rightX: 92, y: 96,
                    leftOffset: CGSize(width: 0, height: pulled ? -28 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? -28 : 0)
                )
            }

        case .wrapWhipTall:
            Path { p in
                p.move(to: CGPoint(x: 42, y: 40)); p.addQuadCurve(to: CGPoint(x: 78, y: 40), control: CGPoint(x: 60, y: 45))
                p.addLine(to: CGPoint(x: 84, y: 110)); p.addQuadCurve(to: CGPoint(x: 36, y: 110), control: CGPoint(x: 60, y: 116)); p.closeSubpath()
            }
            .fill(pink.opacity(0.30))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 42, y: 40)); p.addQuadCurve(to: CGPoint(x: 78, y: 40), control: CGPoint(x: 60, y: 45))
                    p.addLine(to: CGPoint(x: 84, y: 110)); p.addQuadCurve(to: CGPoint(x: 36, y: 110), control: CGPoint(x: 60, y: 116)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            )
            .offset(x: pulled ? 38 : 0, y: pulled ? 8 : 0)
            .rotationEffect(.degrees(pulled ? 14 : 0))
            .opacity(pulled ? 0.25 : 1.0)

        case .sashRipTall:
            Path { p in
                p.move(to: CGPoint(x: 43, y: 37)); p.addQuadCurve(to: CGPoint(x: 56, y: 38), control: CGPoint(x: 51, y: 35))
                p.addCurve(to: CGPoint(x: 80, y: 94), control1: CGPoint(x: 63, y: 54), control2: CGPoint(x: 71, y: 72))
                p.addQuadCurve(to: CGPoint(x: 64, y: 96), control: CGPoint(x: 72, y: 99))
                p.addCurve(to: CGPoint(x: 43, y: 37), control1: CGPoint(x: 57, y: 76), control2: CGPoint(x: 50, y: 56))
                p.closeSubpath()
            }
            .fill(pink.opacity(0.34))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 43, y: 37)); p.addQuadCurve(to: CGPoint(x: 56, y: 38), control: CGPoint(x: 51, y: 35))
                    p.addCurve(to: CGPoint(x: 80, y: 94), control1: CGPoint(x: 63, y: 54), control2: CGPoint(x: 71, y: 72))
                    p.addQuadCurve(to: CGPoint(x: 64, y: 96), control: CGPoint(x: 72, y: 99))
                    p.addCurve(to: CGPoint(x: 43, y: 37), control1: CGPoint(x: 57, y: 76), control2: CGPoint(x: 50, y: 56))
                    p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineJoin: .round))
            )
            .offset(x: pulled ? 38 : 0, y: pulled ? 8 : 0)
            .rotationEffect(.degrees(pulled ? 14 : 0))
            .opacity(pulled ? 0.24 : 1.0)

        case .peepShutter:
            ZStack {
                RoundedRectangle(cornerRadius: 2.5).fill(pink.opacity(0.48)).overlay(RoundedRectangle(cornerRadius: 2.5).stroke(pink, lineWidth: 1.5))
                    .frame(width: 82, height: 8).position(x: 60, y: 13)
                RoundedRectangle(cornerRadius: 3)
                    .fill(pink.opacity(0.36))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(pink, lineWidth: 2.2))
                    .frame(width: 76, height: 128)
                    .position(x: 60, y: 79)
                    .scaleEffect(x: 1.0, y: pulled ? 0.10 : 1.0, anchor: .top)
                    .opacity(pulled ? 0.45 : 0.94)
            }

        case .catwalkStrapSnap:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 49, y: 32)); p.addLine(to: CGPoint(x: 46, y: 43))
                    p.move(to: CGPoint(x: 71, y: 32)); p.addLine(to: CGPoint(x: 74, y: 43))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                .opacity(pulled ? 0.25 : 1.0)
                .offset(y: pulled ? -4 : 0)

                Path { p in
                    p.move(to: CGPoint(x: 48, y: 68)); p.addQuadCurve(to: CGPoint(x: 72, y: 68), control: CGPoint(x: 60, y: 72))
                    p.addCurve(to: CGPoint(x: 80, y: 108), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 82, y: 86))
                    p.addQuadCurve(to: CGPoint(x: 40, y: 108), control: CGPoint(x: 60, y: 114))
                    p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 86), control2: CGPoint(x: 42, y: 76)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 48, y: 68)); p.addQuadCurve(to: CGPoint(x: 72, y: 68), control: CGPoint(x: 60, y: 72))
                        p.addCurve(to: CGPoint(x: 80, y: 108), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 82, y: 86))
                        p.addQuadCurve(to: CGPoint(x: 40, y: 108), control: CGPoint(x: 60, y: 114))
                        p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 86), control2: CGPoint(x: 42, y: 76)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )

                Path { p in
                    p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 47))
                    p.addLine(to: CGPoint(x: 72, y: 68)); p.addQuadCurve(to: CGPoint(x: 48, y: 68), control: CGPoint(x: 60, y: 72)); p.closeSubpath()
                }
                .fill(pink.opacity(0.30))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 47))
                        p.addLine(to: CGPoint(x: 72, y: 68)); p.addQuadCurve(to: CGPoint(x: 48, y: 68), control: CGPoint(x: 60, y: 72)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: 1.0, y: pulled ? -0.60 : 1.0, anchor: UnitPoint(x: 0.5, y: 68.0 / 164.0))
            }

        case .stuckRearStrip, .boardSkirtPanties:
            let ySkirt: CGFloat = (kind == .stuckRearStrip) ? 64 : 66
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 44, y: ySkirt)); p.addQuadCurve(to: CGPoint(x: 76, y: ySkirt), control: CGPoint(x: 60, y: ySkirt + 5))
                    p.addLine(to: CGPoint(x: 84, y: ySkirt + 32)); p.addQuadCurve(to: CGPoint(x: 36, y: ySkirt + 32), control: CGPoint(x: 60, y: ySkirt + 38)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 44, y: ySkirt)); p.addQuadCurve(to: CGPoint(x: 76, y: ySkirt), control: CGPoint(x: 60, y: ySkirt + 5))
                        p.addLine(to: CGPoint(x: 84, y: ySkirt + 32)); p.addQuadCurve(to: CGPoint(x: 36, y: ySkirt + 32), control: CGPoint(x: 60, y: ySkirt + 38)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 0.94 : 1.0, y: pulled ? 0.45 : 1.0, anchor: .top)
                .offset(y: pulled ? -10 : 0)

                Path { p in
                    p.move(to: CGPoint(x: 42, y: 75)); p.addQuadCurve(to: CGPoint(x: 78, y: 75), control: CGPoint(x: 60, y: 81))
                    p.addCurve(to: CGPoint(x: 60, y: 96), control1: CGPoint(x: 72, y: 86), control2: CGPoint(x: 65, y: 92))
                    p.addCurve(to: CGPoint(x: 42, y: 75), control1: CGPoint(x: 55, y: 92), control2: CGPoint(x: 48, y: 86)); p.closeSubpath()
                }
                .fill(pink.opacity(0.30))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 42, y: 75)); p.addQuadCurve(to: CGPoint(x: 78, y: 75), control: CGPoint(x: 60, y: 81))
                        p.addCurve(to: CGPoint(x: 60, y: 96), control1: CGPoint(x: 72, y: 86), control2: CGPoint(x: 65, y: 92))
                        p.addCurve(to: CGPoint(x: 42, y: 75), control1: CGPoint(x: 55, y: 92), control2: CGPoint(x: 48, y: 86)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 1.06 : 1.0, y: pulled ? 0.52 : 1.0)
                .offset(y: pulled ? 34 : 0)

                MinimalHandsPair(
                    leftX: 30, rightX: 90, y: 82,
                    leftOffset: CGSize(width: 0, height: pulled ? 30 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? 30 : 0)
                )
            }

        case .poleWrapSlide:
            Path { p in
                p.move(to: CGPoint(x: 43, y: 42)); p.addQuadCurve(to: CGPoint(x: 77, y: 42), control: CGPoint(x: 60, y: 47))
                p.addLine(to: CGPoint(x: 80, y: 112)); p.addQuadCurve(to: CGPoint(x: 40, y: 112), control: CGPoint(x: 60, y: 118)); p.closeSubpath()
            }
            .fill(pink.opacity(0.30))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 43, y: 42)); p.addQuadCurve(to: CGPoint(x: 77, y: 42), control: CGPoint(x: 60, y: 47))
                    p.addLine(to: CGPoint(x: 80, y: 112)); p.addQuadCurve(to: CGPoint(x: 40, y: 112), control: CGPoint(x: 60, y: 118)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            )
            .scaleEffect(x: pulled ? 1.10 : 1.0, y: pulled ? 0.34 : 1.0)
            .offset(y: pulled ? 52 : 0)
            .opacity(pulled ? 0.85 : 1.0)

        case .turntableWrapOpen:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 44, y: 40)); p.addQuadCurve(to: CGPoint(x: 60, y: 43), control: CGPoint(x: 52, y: 43))
                    p.addLine(to: CGPoint(x: 60, y: 112)); p.addQuadCurve(to: CGPoint(x: 37, y: 110), control: CGPoint(x: 47, y: 114)); p.closeSubpath()
                }
                .fill(pink.opacity(0.30))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 44, y: 40)); p.addQuadCurve(to: CGPoint(x: 60, y: 43), control: CGPoint(x: 52, y: 43))
                        p.addLine(to: CGPoint(x: 60, y: 112)); p.addQuadCurve(to: CGPoint(x: 37, y: 110), control: CGPoint(x: 47, y: 114)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 0.72 : 1.0, y: 1.0)
                .offset(x: pulled ? -16 : 0)
                .rotationEffect(.degrees(pulled ? 10 : 0))
                .opacity(pulled ? 0.48 : 1.0)

                Path { p in
                    p.move(to: CGPoint(x: 76, y: 40)); p.addQuadCurve(to: CGPoint(x: 60, y: 43), control: CGPoint(x: 68, y: 43))
                    p.addLine(to: CGPoint(x: 60, y: 112)); p.addQuadCurve(to: CGPoint(x: 83, y: 110), control: CGPoint(x: 73, y: 114)); p.closeSubpath()
                }
                .fill(pink.opacity(0.30))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 76, y: 40)); p.addQuadCurve(to: CGPoint(x: 60, y: 43), control: CGPoint(x: 68, y: 43))
                        p.addLine(to: CGPoint(x: 60, y: 112)); p.addQuadCurve(to: CGPoint(x: 83, y: 110), control: CGPoint(x: 73, y: 114)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 0.72 : 1.0, y: 1.0)
                .offset(x: pulled ? 16 : 0)
                .rotationEffect(.degrees(pulled ? -10 : 0))
                .opacity(pulled ? 0.48 : 1.0)
            }

        case .auctionSlipDrop:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 47))
                    p.addCurve(to: CGPoint(x: 72, y: 68), control1: CGPoint(x: 77, y: 54), control2: CGPoint(x: 74, y: 62))
                    p.addCurve(to: CGPoint(x: 80, y: 110), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 82, y: 86))
                    p.addQuadCurve(to: CGPoint(x: 40, y: 110), control: CGPoint(x: 60, y: 116))
                    p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 86), control2: CGPoint(x: 42, y: 76))
                    p.addCurve(to: CGPoint(x: 45, y: 42), control1: CGPoint(x: 46, y: 62), control2: CGPoint(x: 43, y: 54)); p.closeSubpath()
                }
                .fill(pink.opacity(0.28))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 47))
                        p.addCurve(to: CGPoint(x: 72, y: 68), control1: CGPoint(x: 77, y: 54), control2: CGPoint(x: 74, y: 62))
                        p.addCurve(to: CGPoint(x: 80, y: 110), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 82, y: 86))
                        p.addQuadCurve(to: CGPoint(x: 40, y: 110), control: CGPoint(x: 60, y: 116))
                        p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 86), control2: CGPoint(x: 42, y: 76))
                        p.addCurve(to: CGPoint(x: 45, y: 42), control1: CGPoint(x: 46, y: 62), control2: CGPoint(x: 43, y: 54)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.50 : 1.0)
                .offset(y: pulled ? 34 : 0)

                MinimalHandsPair(
                    leftX: 30, rightX: 90, y: 58,
                    leftOffset: CGSize(width: 0, height: pulled ? 30 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? 30 : 0)
                )
            }

        case .runwaySnagDress:
            Path { p in
                p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 46))
                p.addCurve(to: CGPoint(x: 72, y: 68), control1: CGPoint(x: 77, y: 54), control2: CGPoint(x: 74, y: 62))
                p.addCurve(to: CGPoint(x: 82, y: 104), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 83, y: 84))
                p.addQuadCurve(to: CGPoint(x: 39, y: 104), control: CGPoint(x: 60, y: 110))
                p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 84), control2: CGPoint(x: 42, y: 76))
                p.addCurve(to: CGPoint(x: 45, y: 42), control1: CGPoint(x: 46, y: 62), control2: CGPoint(x: 43, y: 54)); p.closeSubpath()
            }
            .fill(pink.opacity(0.28))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 45, y: 42)); p.addQuadCurve(to: CGPoint(x: 75, y: 42), control: CGPoint(x: 60, y: 46))
                    p.addCurve(to: CGPoint(x: 72, y: 68), control1: CGPoint(x: 77, y: 54), control2: CGPoint(x: 74, y: 62))
                    p.addCurve(to: CGPoint(x: 82, y: 104), control1: CGPoint(x: 78, y: 76), control2: CGPoint(x: 83, y: 84))
                    p.addQuadCurve(to: CGPoint(x: 39, y: 104), control: CGPoint(x: 60, y: 110))
                    p.addCurve(to: CGPoint(x: 48, y: 68), control1: CGPoint(x: 38, y: 84), control2: CGPoint(x: 42, y: 76))
                    p.addCurve(to: CGPoint(x: 45, y: 42), control1: CGPoint(x: 46, y: 62), control2: CGPoint(x: 43, y: 54)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
            )
            .scaleEffect(x: pulled ? 0.78 : 1.0, y: 1.0, anchor: UnitPoint(x: 91.0 / 120.0, y: 82.0 / 164.0))
            .offset(x: pulled ? 22 : 0, y: pulled ? 3 : 0)
            .rotationEffect(.degrees(pulled ? 9 : 0))
            .opacity(pulled ? 0.32 : 1.0)

        case .dualStripTall, .strappadoDualStrip:
            ZStack {
                if kind == .strappadoDualStrip {
                    Path { p in
                        p.move(to: CGPoint(x: 60, y: 3)); p.addLine(to: CGPoint(x: 60, y: 57))
                        p.move(to: CGPoint(x: 47, y: 58)); p.addQuadCurve(to: CGPoint(x: 73, y: 58), control: CGPoint(x: 60, y: 63))
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
                }

                Path { p in
                    p.move(to: CGPoint(x: 44, y: 46)); p.addQuadCurve(to: CGPoint(x: 76, y: 46), control: CGPoint(x: 60, y: 50))
                    p.addLine(to: CGPoint(x: 75, y: 61)); p.addQuadCurve(to: CGPoint(x: 45, y: 61), control: CGPoint(x: 60, y: 65)); p.closeSubpath()
                }
                .fill(pink.opacity(0.28))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 44, y: 46)); p.addQuadCurve(to: CGPoint(x: 76, y: 46), control: CGPoint(x: 60, y: 50))
                        p.addLine(to: CGPoint(x: 75, y: 61)); p.addQuadCurve(to: CGPoint(x: 45, y: 61), control: CGPoint(x: 60, y: 65)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineJoin: .round))
                )
                .scaleEffect(y: pulled ? 0.54 : 1.0)
                .offset(y: pulled ? 26 : 0)

                Path { p in
                    p.move(to: CGPoint(x: 42, y: 74)); p.addQuadCurve(to: CGPoint(x: 78, y: 74), control: CGPoint(x: 60, y: 80.5))
                    p.addCurve(to: CGPoint(x: 60, y: 96.5), control1: CGPoint(x: 71.5, y: 86), control2: CGPoint(x: 64.5, y: 92))
                    p.addCurve(to: CGPoint(x: 42, y: 74), control1: CGPoint(x: 55.5, y: 92), control2: CGPoint(x: 48.5, y: 86))
                    p.closeSubpath()
                }
                .fill(pink.opacity(0.29))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 42, y: 74)); p.addQuadCurve(to: CGPoint(x: 78, y: 74), control: CGPoint(x: 60, y: 80.5))
                        p.addCurve(to: CGPoint(x: 60, y: 96.5), control1: CGPoint(x: 71.5, y: 86), control2: CGPoint(x: 64.5, y: 92))
                        p.addCurve(to: CGPoint(x: 42, y: 74), control1: CGPoint(x: 55.5, y: 92), control2: CGPoint(x: 48.5, y: 86))
                        p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.3, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.54 : 1.0)
                .offset(y: pulled ? 34 : 0)

                MinimalHandsPair(
                    leftX: 30, rightX: 90, y: 76,
                    leftOffset: CGSize(width: 0, height: pulled ? 30 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? 30 : 0)
                )
            }

        case .sidePullPanties:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 27, y: 46)); p.addQuadCurve(to: CGPoint(x: 93, y: 46), control: CGPoint(x: 60, y: 54))
                    p.addLine(to: CGPoint(x: 94, y: 55)); p.addQuadCurve(to: CGPoint(x: 26, y: 55), control: CGPoint(x: 60, y: 61)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 27, y: 46)); p.addQuadCurve(to: CGPoint(x: 93, y: 46), control: CGPoint(x: 60, y: 54))
                        p.addLine(to: CGPoint(x: 94, y: 55)); p.addQuadCurve(to: CGPoint(x: 26, y: 55), control: CGPoint(x: 60, y: 61)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                )
                Path { p in
                    p.move(to: CGPoint(x: 28, y: 55)); p.addQuadCurve(to: CGPoint(x: 92, y: 55), control: CGPoint(x: 60, y: 61))
                    p.addCurve(to: CGPoint(x: 60, y: 77), control1: CGPoint(x: 78, y: 60), control2: CGPoint(x: 67, y: 67))
                    p.addCurve(to: CGPoint(x: 28, y: 55), control1: CGPoint(x: 53, y: 67), control2: CGPoint(x: 42, y: 60)); p.closeSubpath()
                }
                .fill(pink.opacity(0.28))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 28, y: 55)); p.addQuadCurve(to: CGPoint(x: 92, y: 55), control: CGPoint(x: 60, y: 61))
                        p.addCurve(to: CGPoint(x: 60, y: 77), control1: CGPoint(x: 78, y: 60), control2: CGPoint(x: 67, y: 67))
                        p.addCurve(to: CGPoint(x: 28, y: 55), control1: CGPoint(x: 53, y: 67), control2: CGPoint(x: 42, y: 60)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 0.72 : 1.0, y: 1.0)
                .offset(x: pulled ? 12 : 0)
            }

        case .pasties:
            ZStack {
                Image(systemName: "xmark").font(.system(size: 13, weight: .heavy)).foregroundStyle(pink)
                    .position(x: 40.5, y: 64.5).offset(x: pulled ? -15 : 0, y: pulled ? -12 : 0).opacity(pulled ? 0.15 : 1.0)
                Image(systemName: "xmark").font(.system(size: 13, weight: .heavy)).foregroundStyle(pink)
                    .position(x: 79.5, y: 64.5).offset(x: pulled ? 15 : 0, y: pulled ? -12 : 0).opacity(pulled ? 0.15 : 1.0)
                MinimalHandsPair(
                    leftX: 22, rightX: 98, y: 60,
                    leftOffset: CGSize(width: pulled ? -15 : 0, height: pulled ? -12 : 0),
                    rightOffset: CGSize(width: pulled ? 15 : 0, height: pulled ? -12 : 0)
                )
            }

        case .doubleYank, .rearDoubleStrip:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 34, y: 31)); p.addQuadCurve(to: CGPoint(x: 86, y: 31), control: CGPoint(x: 60, y: 36))
                    p.addLine(to: CGPoint(x: 88, y: 58)); p.addQuadCurve(to: CGPoint(x: 32, y: 58), control: CGPoint(x: 60, y: 63)); p.closeSubpath()
                }
                .fill(pink.opacity(0.26))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 34, y: 31)); p.addQuadCurve(to: CGPoint(x: 86, y: 31), control: CGPoint(x: 60, y: 36))
                        p.addLine(to: CGPoint(x: 88, y: 58)); p.addQuadCurve(to: CGPoint(x: 32, y: 58), control: CGPoint(x: 60, y: 63)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .scaleEffect(y: pulled ? 0.50 : 1.0, anchor: .top)
                .offset(y: pulled ? -14 : 0)

                Path { p in
                    let y0: CGFloat = (kind == .doubleYank) ? 77 : 50
                    p.move(to: CGPoint(x: 33, y: y0)); p.addQuadCurve(to: CGPoint(x: 87, y: y0), control: CGPoint(x: 60, y: y0 + 7))
                    p.addLine(to: CGPoint(x: 87, y: y0 + 8)); p.addCurve(to: CGPoint(x: 60, y: y0 + 24), control1: CGPoint(x: 76, y: y0 + 13), control2: CGPoint(x: 66, y: y0 + 18))
                    p.addCurve(to: CGPoint(x: 33, y: y0 + 8), control1: CGPoint(x: 54, y: y0 + 18), control2: CGPoint(x: 44, y: y0 + 13)); p.closeSubpath()
                }
                .fill(pink.opacity(0.28))
                .overlay(
                    Path { p in
                        let y0: CGFloat = (kind == .doubleYank) ? 77 : 50
                        p.move(to: CGPoint(x: 33, y: y0)); p.addQuadCurve(to: CGPoint(x: 87, y: y0), control: CGPoint(x: 60, y: y0 + 7))
                        p.addLine(to: CGPoint(x: 87, y: y0 + 8)); p.addCurve(to: CGPoint(x: 60, y: y0 + 24), control1: CGPoint(x: 76, y: y0 + 13), control2: CGPoint(x: 66, y: y0 + 18))
                        p.addCurve(to: CGPoint(x: 33, y: y0 + 8), control1: CGPoint(x: 54, y: y0 + 18), control2: CGPoint(x: 44, y: y0 + 13)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineJoin: .round))
                )
                .scaleEffect(x: pulled ? 1.05 : 1.0, y: pulled ? 0.54 : 1.0)
                .offset(y: pulled ? 28 : 0)

                MinimalHandsPair(
                    leftX: 22, rightX: 98, y: (kind == .doubleYank) ? 80 : 54,
                    leftOffset: CGSize(width: 0, height: pulled ? 28 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? 28 : 0)
                )
            }

        case .wedgie:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 32, y: 48)); p.addQuadCurve(to: CGPoint(x: 88, y: 48), control: CGPoint(x: 60, y: 57))
                    p.addLine(to: CGPoint(x: 88, y: 53)); p.addCurve(to: CGPoint(x: 61.5, y: 78), control1: CGPoint(x: 73, y: 59), control2: CGPoint(x: 64, y: 66))
                    p.addLine(to: CGPoint(x: 58.5, y: 78)); p.addCurve(to: CGPoint(x: 32, y: 53), control1: CGPoint(x: 56, y: 66), control2: CGPoint(x: 47, y: 59)); p.closeSubpath()
                }
                .fill(pink.opacity(0.34))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 32, y: 48)); p.addQuadCurve(to: CGPoint(x: 88, y: 48), control: CGPoint(x: 60, y: 57))
                        p.addLine(to: CGPoint(x: 88, y: 53)); p.addCurve(to: CGPoint(x: 61.5, y: 78), control1: CGPoint(x: 73, y: 59), control2: CGPoint(x: 64, y: 66))
                        p.addLine(to: CGPoint(x: 58.5, y: 78)); p.addCurve(to: CGPoint(x: 32, y: 53), control1: CGPoint(x: 56, y: 66), control2: CGPoint(x: 47, y: 59)); p.closeSubpath()
                    }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))
                )
                .scaleEffect(y: pulled ? 0.68 : 1.0)
                .offset(y: pulled ? -15 : 0)

                MinimalHandsPair(
                    leftX: 23, rightX: 97, y: 48,
                    leftOffset: CGSize(width: 0, height: pulled ? -22 : 0),
                    rightOffset: CGSize(width: 0, height: pulled ? -22 : 0)
                )
            }
        }
    }

    @ViewBuilder
    private func propView(_ prop: PropKind) -> some View {
        switch prop {
        case .audience:
            ZStack {
                ForEach([16.0, 36.0, 60.0, 84.0, 104.0], id: \.self) { cx in
                    Circle()
                        .fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0))
                        .overlay(Circle().stroke(Color.white.opacity(0.42), lineWidth: 1.3))
                        .frame(width: 7, height: 7)
                        .position(x: cx, y: 153)
                }
                RoundedRectangle(cornerRadius: 1).fill(pink.opacity(0.5)).frame(width: 4, height: 6.5).position(x: 26, y: 148).opacity(pulled ? 1 : 0.35)
                RoundedRectangle(cornerRadius: 1).fill(pink.opacity(0.5)).frame(width: 4, height: 6.5).position(x: 94, y: 148).opacity(pulled ? 1 : 0.35)
            }
        case .auctionPaddles:
            HStack(spacing: 78) {
                RoundedRectangle(cornerRadius: 2).fill(pink.opacity(0.45)).overlay(RoundedRectangle(cornerRadius: 2).stroke(pink, lineWidth: 1.2)).frame(width: 11, height: 8)
                RoundedRectangle(cornerRadius: 2).fill(pink.opacity(0.45)).overlay(RoundedRectangle(cornerRadius: 2).stroke(pink, lineWidth: 1.2)).frame(width: 11, height: 8)
            }
            .position(x: 60, y: pulled ? 132 : 142)
            .opacity(pulled ? 1 : 0.3)
        case .spotlight:
            Path { p in
                p.move(to: CGPoint(x: 44, y: 2)); p.addLine(to: CGPoint(x: 76, y: 2))
                p.addLine(to: CGPoint(x: 108, y: 148)); p.addLine(to: CGPoint(x: 12, y: 148)); p.closeSubpath()
            }
            .fill(pink.opacity(0.09))
        case .pedestal:
            ZStack {
                RoundedRectangle(cornerRadius: 3).fill(pink.opacity(0.22)).overlay(RoundedRectangle(cornerRadius: 3).stroke(pink, lineWidth: 1.6))
                    .frame(width: 68, height: 9).position(x: 60, y: 149)
                RoundedRectangle(cornerRadius: 1.2).fill(Color.black.opacity(0.75)).overlay(RoundedRectangle(cornerRadius: 1.2).stroke(Color.white.opacity(0.6), lineWidth: 0.9))
                    .frame(width: 16, height: 5.5).position(x: 60, y: 149)
            }
        case .turntableBase:
            ZStack {
                Ellipse().fill(pink.opacity(0.22)).overlay(Ellipse().stroke(pink, lineWidth: 1.8))
                    .frame(width: 68, height: 12).position(x: 60, y: 148)
                Ellipse().stroke(Color.white.opacity(0.42), lineWidth: 1.0)
                    .frame(width: 52, height: 7).position(x: 60, y: 146.5)
            }
        case .glassCage:
            RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.035)).overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.38), lineWidth: 1.7))
                .frame(width: 80, height: 136).position(x: 60, y: 78)
        case .glassCageTies:
            Path { p in
                p.move(to: CGPoint(x: 23, y: 12)); p.addLine(to: CGPoint(x: 47, y: 16))
                p.move(to: CGPoint(x: 97, y: 12)); p.addLine(to: CGPoint(x: 73, y: 16))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
        case .glassFront:
            Path { p in
                p.move(to: CGPoint(x: 26, y: 18)); p.addLine(to: CGPoint(x: 39, y: 31))
                p.move(to: CGPoint(x: 26, y: 30)); p.addLine(to: CGPoint(x: 34, y: 38))
            }
            .stroke(Color.white.opacity(0.26), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
        case .stagePole:
            ZStack {
                Path { p in p.move(to: CGPoint(x: 60, y: 4)); p.addLine(to: CGPoint(x: 60, y: 152)) }
                    .stroke(Color.white.opacity(0.56), style: StrokeStyle(lineWidth: 3.2, lineCap: .round))
                Ellipse().fill(pink.opacity(0.18)).overlay(Ellipse().stroke(pink, lineWidth: 1.4))
                    .frame(width: 56, height: 9).position(x: 60, y: 152)
            }
        case .boardFrame:
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.035)).overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.36), lineWidth: 1.8))
                    .frame(width: 96, height: 94).position(x: 60, y: 57)
                Path { p in p.move(to: CGPoint(x: 10, y: 104)); p.addLine(to: CGPoint(x: 110, y: 104)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            }
        case .runway:
            Path { p in
                p.move(to: CGPoint(x: 22, y: 148)); p.addLine(to: CGPoint(x: 41, y: 114))
                p.addLine(to: CGPoint(x: 79, y: 114)); p.addLine(to: CGPoint(x: 98, y: 148)); p.closeSubpath()
            }
            .fill(pink.opacity(0.14)).overlay(
                Path { p in
                    p.move(to: CGPoint(x: 22, y: 148)); p.addLine(to: CGPoint(x: 41, y: 114))
                    p.addLine(to: CGPoint(x: 79, y: 114)); p.addLine(to: CGPoint(x: 98, y: 148)); p.closeSubpath()
                }.stroke(pink.opacity(0.55), lineWidth: 1.4)
            )
        case .stanchion:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 91, y: 84)); p.addLine(to: CGPoint(x: 91, y: 144))
                    p.move(to: CGPoint(x: 91, y: 87)); p.addQuadCurve(to: CGPoint(x: 114, y: 89), control: CGPoint(x: 103, y: 100))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
                Circle().fill(Color.white).frame(width: 5.2, height: 5.2).position(x: 91, y: 82)
            }
        case .snagHook:
            Path { p in
                p.move(to: CGPoint(x: 112, y: 44)); p.addLine(to: CGPoint(x: 112, y: 84))
                p.move(to: CGPoint(x: 112, y: 62)); p.addLine(to: CGPoint(x: 96, y: 62))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        case .ringLight:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 60, y: 128)); p.addLine(to: CGPoint(x: 60, y: 158))
                    p.move(to: CGPoint(x: 60, y: 144)); p.addLine(to: CGPoint(x: 44, y: 158))
                    p.move(to: CGPoint(x: 60, y: 144)); p.addLine(to: CGPoint(x: 76, y: 158))
                }
                .stroke(Color.white.opacity(0.32), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                Circle().stroke(pink.opacity(0.76), lineWidth: 3.0).frame(width: 104, height: 104).position(x: 60, y: 76)
                Circle().fill(pink).frame(width: 4.5, height: 4.5).position(x: 21, y: 17.5).opacity(pulled ? 1 : 0.3)
            }
        case .liveHearts:
            HStack(spacing: 56) {
                Image(systemName: "heart.fill").font(.system(size: 10))
                Image(systemName: "heart.fill").font(.system(size: 10))
            }
            .foregroundStyle(pink).position(x: 60, y: pulled ? 122 : 140).opacity(pulled ? 0.96 : 0.22)
        case .xFrame:
            Path { p in
                p.move(to: CGPoint(x: 16, y: 14)); p.addLine(to: CGPoint(x: 104, y: 152))
                p.move(to: CGPoint(x: 104, y: 14)); p.addLine(to: CGPoint(x: 16, y: 152))
            }
            .stroke(pink.opacity(0.65), style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
        case .spreaderBar:
            Path { p in p.move(to: CGPoint(x: 28, y: 145)); p.addLine(to: CGPoint(x: 92, y: 145)) }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
        case .overheadBar, .curtainRod:
            Path { p in p.move(to: CGPoint(x: 18, y: 12)); p.addLine(to: CGPoint(x: 102, y: 12)) }
                .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
        case .gymPullUpBar:
            ZStack {
                Path { p in p.move(to: CGPoint(x: 14, y: 14)); p.addLine(to: CGPoint(x: 106, y: 14)) }
                    .stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.6).fill(pink).frame(width: 9, height: 3.6).position(x: 47, y: 14)
                RoundedRectangle(cornerRadius: 1.6).fill(pink).frame(width: 9, height: 3.6).position(x: 73, y: 14)
            }
        case .balanceBeam:
            ZStack {
                RoundedRectangle(cornerRadius: 2).fill(pink.opacity(0.20)).overlay(RoundedRectangle(cornerRadius: 2).stroke(pink, lineWidth: 1.5))
                    .frame(width: 74, height: 6).position(x: 60, y: 149)
            }
        case .centerPole:
            Path { p in p.move(to: CGPoint(x: 60, y: 6)); p.addLine(to: CGPoint(x: 60, y: 156)) }
                .stroke(Color.white.opacity(0.48), style: StrokeStyle(lineWidth: 3.0, lineCap: .round))
        case .broomBar:
            Path { p in p.move(to: CGPoint(x: 6, y: 37.5)); p.addLine(to: CGPoint(x: 102, y: 37.5)) }
                .stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
        case .pilloryFrame, .lowStocks:
            let barY: CGFloat = (prop == .lowStocks) ? 45 : 40
            let footY: CGFloat = (prop == .lowStocks) ? 140 : 152
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 20, y: barY + 6)); p.addLine(to: CGPoint(x: 20, y: footY))
                    p.move(to: CGPoint(x: 100, y: barY + 6)); p.addLine(to: CGPoint(x: 100, y: footY))
                }
                .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                RoundedRectangle(cornerRadius: 3).fill(pink.opacity(0.26)).overlay(RoundedRectangle(cornerRadius: 3).stroke(pink, lineWidth: 2.0))
                    .frame(width: 92, height: 12).position(x: 60, y: barY)
                Circle().fill(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)).overlay(Circle().stroke(pink, lineWidth: 1.5)).frame(width: 8.2, height: 8.2).position(x: 38, y: barY)
                Circle().fill(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)).overlay(Circle().stroke(pink, lineWidth: 1.5)).frame(width: 11.0, height: 11.0).position(x: 60, y: barY)
                Circle().fill(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)).overlay(Circle().stroke(pink, lineWidth: 1.5)).frame(width: 8.2, height: 8.2).position(x: 82, y: barY)
            }
        case .chair:
            RoundedRectangle(cornerRadius: 2).stroke(Color.white.opacity(0.42), lineWidth: 2.0)
                .frame(width: 60, height: 7).position(x: 60, y: 92)
        case .poolLadder:
            Path { p in
                p.move(to: CGPoint(x: 47, y: 16))
                p.addCurve(to: CGPoint(x: 33, y: 25), control1: CGPoint(x: 40, y: 11), control2: CGPoint(x: 33, y: 14))
                p.addLine(to: CGPoint(x: 33, y: 144))
                p.move(to: CGPoint(x: 73, y: 16))
                p.addCurve(to: CGPoint(x: 87, y: 25), control1: CGPoint(x: 80, y: 11), control2: CGPoint(x: 87, y: 14))
                p.addLine(to: CGPoint(x: 87, y: 144))
                p.move(to: CGPoint(x: 33, y: 58)); p.addLine(to: CGPoint(x: 87, y: 58))
                p.move(to: CGPoint(x: 33, y: 98)); p.addLine(to: CGPoint(x: 87, y: 98))
                p.move(to: CGPoint(x: 33, y: 134)); p.addLine(to: CGPoint(x: 87, y: 134))
            }
            .stroke(Color.white.opacity(0.50), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        case .waterRipples, .subwayGrate:
            Path { p in
                p.move(to: CGPoint(x: 14, y: prop == .subwayGrate ? 122 : 148))
                p.addLine(to: CGPoint(x: 106, y: prop == .subwayGrate ? 122 : 148))
            }
            .stroke(pink.opacity(0.55), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        case .dunkTarget:
            Circle().fill(pink.opacity(0.22)).overlay(Circle().stroke(pink, lineWidth: 2.0))
                .frame(width: 18, height: 18).position(x: 102, y: 64).scaleEffect(pulled ? 1.12 : 0.9)
        case .limboPole:
            Path { p in p.move(to: CGPoint(x: 12, y: 42)); p.addLine(to: CGPoint(x: 108, y: 42)) }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
        case .pulleyRope, .strappadoRope:
            Path { p in p.move(to: CGPoint(x: 60, y: 4)); p.addLine(to: CGPoint(x: 60, y: prop == .strappadoRope ? 58 : 22)) }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
        case .windowFrame:
            ZStack {
                RoundedRectangle(cornerRadius: 3).stroke(pink, lineWidth: 2.2).frame(width: 76, height: 42).position(x: 60, y: 39)
                Path { p in p.move(to: CGPoint(x: 12, y: 64)); p.addLine(to: CGPoint(x: 108, y: 64)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
            }
        case .blindfoldLeash:
            Path { p in
                p.move(to: CGPoint(x: 53, y: 23)); p.addLine(to: CGPoint(x: 67, y: 23))
                p.move(to: CGPoint(x: 64, y: 32)); p.addQuadCurve(to: CGPoint(x: 112, y: 46), control: CGPoint(x: 86, y: 38))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
        case .cuffsBehind:
            Path { p in p.move(to: CGPoint(x: 47, y: 62)); p.addQuadCurve(to: CGPoint(x: 73, y: 62), control: CGPoint(x: 60, y: 66)) }
                .stroke(pink, style: StrokeStyle(lineWidth: 2.1, lineCap: .round, dash: [3, 2]))
        case .shibari:
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 50, y: 22)); p.addLine(to: CGPoint(x: 60, y: 36)); p.addLine(to: CGPoint(x: 70, y: 22))
                    p.move(to: CGPoint(x: 35, y: 42)); p.addQuadCurve(to: CGPoint(x: 85, y: 42), control: CGPoint(x: 60, y: 46))
                    p.move(to: CGPoint(x: 31, y: 74)); p.addQuadCurve(to: CGPoint(x: 89, y: 74), control: CGPoint(x: 60, y: 79))
                    p.move(to: CGPoint(x: 36, y: 42)); p.addLine(to: CGPoint(x: 48, y: 56)); p.addLine(to: CGPoint(x: 34, y: 74))
                    p.move(to: CGPoint(x: 84, y: 42)); p.addLine(to: CGPoint(x: 72, y: 56)); p.addLine(to: CGPoint(x: 86, y: 74))
                    p.move(to: CGPoint(x: 48, y: 56)); p.addLine(to: CGPoint(x: 60, y: 44)); p.addLine(to: CGPoint(x: 72, y: 56)); p.addLine(to: CGPoint(x: 60, y: 75)); p.closeSubpath()
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))
                Circle().fill(Color.white).frame(width: 4.2, height: 4.2).position(x: 60, y: 44)
            }
        case .heartStamp:
            Image(systemName: "heart.fill").font(.system(size: 13)).foregroundStyle(pink)
                .position(x: 60, y: 43).scaleEffect(pulled ? 1.18 : 0.4).opacity(pulled ? 0.96 : 0.0)
        case .spankPaddle:
            ZStack {
                Ellipse().fill(pink.opacity(0.36)).frame(width: 18, height: 13).position(x: 72, y: 70).opacity(pulled ? 1.0 : 0.0)
                RoundedRectangle(cornerRadius: 4).fill(pink.opacity(0.45)).overlay(RoundedRectangle(cornerRadius: 4).stroke(pink, lineWidth: 1.8))
                    .frame(width: 18, height: 11).position(x: pulled ? 82 : 98, y: 72).rotationEffect(.degrees(pulled ? -18 : 22))
            }
        case .scissors:
            HStack(spacing: 64) {
                Image(systemName: "scissors").font(.system(size: 13, weight: .bold))
                Image(systemName: "scissors").font(.system(size: 13, weight: .bold)).scaleEffect(x: -1, y: 1)
            }
            .foregroundStyle(pink).position(x: 60, y: 52).scaleEffect(pulled ? 1.08 : 0.92)
        }
    }
}

private struct LockerHallwayPhase {
    let cycle: Double        // 0.0 ..< 1.0 over 3.6s
    let yank: CGFloat        // 0 -> 1 sharp snap between 0.13..0.20
    let pooled: CGFloat      // 0 -> 1 cross-fade to ankle-pooled pants
    let waddlePhase: Double  // continuous sine angle during 0.24..0.88
    let waddleEnv: CGFloat   // smooth envelope for hallway waddle
    let hallProgress: CGFloat // 0..1 forward waddle progression
    let hallScale: CGFloat    // corridor recedes 1.08 -> 0.945 behind her
    let bodyScale: CGFloat    // figure advances 0.96 -> 1.055 toward viewer
    let bodyForwardY: CGFloat // subtle downward foreground advance
    let floorPass1: CGFloat   // 0..1 floor tile sweep (bottom -> horizon)
    let floorPass2: CGFloat   // 0..1 staggered floor tile sweep
    let handOpacity: Double
    let handY: CGFloat
    let handOutX: CGFloat
    let yankFxOpacity: Double
    let yankFxY: CGFloat
    let phoneFlash: Double

    static func evaluate(at date: Date) -> LockerHallwayPhase {
        let t = date.timeIntervalSinceReferenceDate
        let c = t.truncatingRemainder(dividingBy: 3.6) / 3.6
        let cycle = c < 0 ? c + 1.0 : c

        func clamp01(_ v: Double) -> Double { min(1.0, max(0.0, v)) }
        func easeOut(_ v: Double) -> Double { let x = clamp01(v); return 1.0 - pow(1.0 - x, 3.0) }

        let yank: CGFloat = {
            if cycle < 0.13 { return 0 }
            if cycle < 0.20 { return CGFloat(easeOut((cycle - 0.13) / 0.07)) }
            if cycle < 0.90 { return 1 }
            return CGFloat(1.0 - easeOut((cycle - 0.90) / 0.08))
        }()

        let pooled: CGFloat = {
            if cycle < 0.185 { return 0 }
            if cycle < 0.22 { return CGFloat(clamp01((cycle - 0.185) / 0.035)) }
            if cycle < 0.89 { return 1 }
            return CGFloat(1.0 - clamp01((cycle - 0.89) / 0.06))
        }()

        let waddleEnv: CGFloat = {
            if cycle < 0.23 { return 0 }
            if cycle < 0.28 { return CGFloat((cycle - 0.23) / 0.05) }
            if cycle < 0.84 { return 1 }
            if cycle < 0.92 { return CGFloat(1.0 - (cycle - 0.84) / 0.08) }
            return 0
        }()
        let waddlePhase = max(0.0, (cycle - 0.23) / 0.65) * .pi * 6.0

        let hallProgress: CGFloat = {
            if cycle < 0.22 { return 0 }
            if cycle < 0.88 { return CGFloat((cycle - 0.22) / 0.66) }
            return CGFloat(max(0.0, 1.0 - (cycle - 0.88) / 0.08))
        }()
        let hallScale: CGFloat = 1.08 - hallProgress * 0.135
        let bodyScale: CGFloat = 0.96 + hallProgress * 0.095
        let bodyForwardY: CGFloat = -1.0 + hallProgress * 3.8

        let floorPass1 = (hallProgress * 2.0).truncatingRemainder(dividingBy: 1.0)
        let floorPass2 = ((hallProgress * 2.0) + 0.5).truncatingRemainder(dividingBy: 1.0)

        let handOpacity: Double = {
            if cycle < 0.07 { return clamp01(cycle / 0.07) * 0.96 }
            if cycle < 0.21 { return 0.98 }
            if cycle < 0.26 { return (1.0 - clamp01((cycle - 0.21) / 0.05)) * 0.96 }
            return 0.0
        }()
        let handY: CGFloat = {
            if cycle < 0.12 { return 0 }
            if cycle < 0.14 { return -1.8 * CGFloat((cycle - 0.12) / 0.02) }
            if cycle < 0.20 { return -1.8 + 62.8 * CGFloat(easeOut((cycle - 0.14) / 0.06)) }
            if cycle < 0.26 { return 61.0 - 11.0 * CGFloat((cycle - 0.20) / 0.06) }
            return 50.0
        }()
        let handOutX: CGFloat = {
            if cycle < 0.07 { return -9.0 * CGFloat(1.0 - cycle / 0.07) }
            if cycle < 0.20 { return 3.2 * yank }
            return -10.0 * CGFloat(clamp01((cycle - 0.20) / 0.06))
        }()

        let yankFxOpacity: Double = {
            if cycle < 0.13 || cycle > 0.27 { return 0 }
            if cycle < 0.17 { return clamp01((cycle - 0.13) / 0.04) }
            return 1.0 - clamp01((cycle - 0.17) / 0.10)
        }()
        let yankFxY: CGFloat = -6.0 + 34.0 * CGFloat(clamp01((cycle - 0.13) / 0.14))

        let flash1 = (cycle > 0.19 && cycle < 0.26) ? 1.0 : 0.22
        let flash2 = (cycle > 0.40 && cycle < 0.47) ? 0.95 : 0.22
        let flash3 = (cycle > 0.66 && cycle < 0.73) ? 0.90 : 0.22
        let phoneFlash = max(flash1, max(flash2, flash3))

        return LockerHallwayPhase(
            cycle: cycle,
            yank: yank,
            pooled: pooled,
            waddlePhase: waddlePhase,
            waddleEnv: waddleEnv,
            hallProgress: hallProgress,
            hallScale: hallScale,
            bodyScale: bodyScale,
            bodyForwardY: bodyForwardY,
            floorPass1: floorPass1,
            floorPass2: floorPass2,
            handOpacity: handOpacity,
            handY: handY,
            handOutX: handOutX,
            yankFxOpacity: yankFxOpacity,
            yankFxY: yankFxY,
            phoneFlash: phoneFlash
        )
    }
}

private struct LockerHallwaySceneView: View {
    let pulled: Bool
    let pink: Color

    private let darkFill = Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0)

    var body: some View {
        VFThrottledAnimationTimeline(fps: 30.0) { date in
            let ph = LockerHallwayPhase.evaluate(at: date)
            let sway = CGFloat(sin(ph.waddlePhase)) * ph.waddleEnv
            let bob = -abs(CGFloat(sin(ph.waddlePhase))) * 2.0 * ph.waddleEnv
            let startleJump: CGFloat = (ph.cycle > 0.13 && ph.cycle < 0.22)
                ? -3.0 * CGFloat(sin(((ph.cycle - 0.13) / 0.09) * .pi))
                : 0.0

            ZStack {
                fullBleedHallwayBackdrop(phase: ph)
                hallwayRecedingDepth(t: timeline.date.timeIntervalSinceReferenceDate, env: Double(ph.waddleEnv))

                ZStack {
                    yankStreaks(phase: ph)

                    ZStack {
                        womanSilhouette(phase: ph, sway: sway)
                        pigtailScrunchies
                        lockerBlush(opacity: Double(ph.waddleEnv))
                        knottedLongSleeveShirt(phase: ph, sway: sway)
                        animatedPantsAndPool(phase: ph, sway: sway)
                        waistbandHands(phase: ph)
                    }
                    .frame(width: 120, height: 164)
                    .scaleEffect(ph.bodyScale, anchor: UnitPoint(x: 0.5, y: 148.0 / 164.0))
                    .offset(x: sway * 3.2, y: bob + startleJump + ph.bodyForwardY)
                    .rotationEffect(.degrees(Double(sway) * 4.8), anchor: UnitPoint(x: 0.5, y: 148.0 / 164.0))
                }
                .frame(width: 120, height: 164)
                .scaleEffect(1.02)
                .position(x: 160, y: 162)
            }
            .frame(width: 320, height: 320)
            .clipped()
        }
    }

    private func fullBleedHallwayBackdrop(phase ph: LockerHallwayPhase) -> some View {
        let wallFill = Color(red: 19.0 / 255.0, green: 16.0 / 255.0, blue: 28.0 / 255.0)
        let ceilFill = Color(red: 16.0 / 255.0, green: 14.0 / 255.0, blue: 23.0 / 255.0)
        let floorFill = Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 17.0 / 255.0)
        return ZStack {
            Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 19.0 / 255.0)
            Path { p in
                p.move(to: CGPoint(x: 0, y: 0)); p.addLine(to: CGPoint(x: 320, y: 0)); p.addLine(to: CGPoint(x: 320, y: 54))
                p.addLine(to: CGPoint(x: 195.2, y: 128.9)); p.addLine(to: CGPoint(x: 124.8, y: 128.9)); p.addLine(to: CGPoint(x: 0, y: 54)); p.closeSubpath()
            }.fill(ceilFill)
            Path { p in
                p.move(to: CGPoint(x: 0, y: 54)); p.addLine(to: CGPoint(x: 124.8, y: 128.9)); p.addLine(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 0, y: 254)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 54)); p.addLine(to: CGPoint(x: 195.2, y: 128.9)); p.addLine(to: CGPoint(x: 195.2, y: 172.9)); p.addLine(to: CGPoint(x: 320, y: 254)); p.closeSubpath()
            }.fill(wallFill)
            Path { p in
                p.move(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 195.2, y: 172.9))
                p.addLine(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 320, y: 320))
                p.addLine(to: CGPoint(x: 0, y: 320)); p.addLine(to: CGPoint(x: 0, y: 254)); p.closeSubpath()
            }.fill(floorFill)

            Rectangle()
                .fill(Color(red: 10.0 / 255.0, green: 9.0 / 255.0, blue: 16.0 / 255.0))
                .overlay(Rectangle().stroke(Color.white.opacity(0.18), lineWidth: 1.0))
                .frame(width: 70.4, height: 44.0).position(x: 160, y: 150.9)
            Path { p in
                p.move(to: CGPoint(x: 160, y: 128.9)); p.addLine(to: CGPoint(x: 160, y: 172.9))
                p.move(to: CGPoint(x: 149, y: 152)); p.addLine(to: CGPoint(x: 157, y: 152))
                p.move(to: CGPoint(x: 163, y: 152)); p.addLine(to: CGPoint(x: 171, y: 152))
            }
            .stroke(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 0.9, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 0, y: 54)); p.addLine(to: CGPoint(x: 124.8, y: 128.9))
                p.move(to: CGPoint(x: 320, y: 54)); p.addLine(to: CGPoint(x: 195.2, y: 128.9))
                p.move(to: CGPoint(x: 0, y: 254)); p.addLine(to: CGPoint(x: 124.8, y: 172.9))
                p.move(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 195.2, y: 172.9))
            }
            .stroke(Color.white.opacity(0.30), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 74, y: 0)); p.addLine(to: CGPoint(x: 141, y: 128.9))
                p.move(to: CGPoint(x: 246, y: 0)); p.addLine(to: CGPoint(x: 179, y: 128.9))
                p.move(to: CGPoint(x: 140, y: 172.9)); p.addLine(to: CGPoint(x: 22, y: 320))
                p.move(to: CGPoint(x: 151, y: 172.9)); p.addLine(to: CGPoint(x: 106, y: 320))
                p.move(to: CGPoint(x: 169, y: 172.9)); p.addLine(to: CGPoint(x: 214, y: 320))
                p.move(to: CGPoint(x: 180, y: 172.9)); p.addLine(to: CGPoint(x: 298, y: 320))
            }
            .stroke(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 0.95, lineCap: .round))
        }
    }

    private func syncedHallWalkProgress(t: Double) -> Double {
        let period = 3.6
        let cycles = floor(t / period)
        let rem = (t - cycles * period) / period
        let frac: Double
        if rem <= 0.22 {
            frac = 0.0
        } else if rem >= 0.90 {
            frac = 1.0
        } else {
            let x = (rem - 0.22) / (0.90 - 0.22)
            frac = 0.82 * x + 0.18 * (0.5 - 0.5 * cos(.pi * x))
        }
        return (cycles + frac) * (2.0 / 6.0)
    }

    @ViewBuilder
    private func hallwayStandingPerson(t: Double, env: Double, isLeft: Bool, x: CGFloat, sc: CGFloat, pose: Int, hair: Int, recPulse: Double) -> some View {
        let dir: CGFloat = isLeft ? 1.0 : -1.0
        let headY: CGFloat = 157.0
        let py: CGFloat = pose == 1 ? headY - 4.5 : (pose == 2 ? headY + 2.6 : headY + 1.2)
        let px: CGFloat = x + (pose == 2 ? 14.2 : 15.6) * dir
        let lPhase = t * (14.2 + Double(pose % 3) * 1.1) + Double(x) * 0.13
        let lBob = CGFloat(-abs(sin(lPhase))) * 3.1 * CGFloat(env)
        let lTilt = sin(lPhase) * 3.4 * env
        let lSY = 1.0 + CGFloat(abs(sin(lPhase))) * 0.04 * CGFloat(env)
        let haP = ((t + Double(x) * 0.02).truncatingRemainder(dividingBy: 1.25)) / 1.25
        ZStack {
            Circle().fill(darkFill).overlay(Circle().stroke(Color.white.opacity(0.74), lineWidth: 1.08))
                .frame(width: 7.8, height: 7.8).position(x: x, y: headY)
            if hair == 1 {
                Path { p in
                    p.move(to: CGPoint(x: x - 3.6 * dir, y: headY - 2.4))
                    p.addLine(to: CGPoint(x: x + 4.8 * dir, y: headY - 1.6))
                    p.addLine(to: CGPoint(x: x + 1.5 * dir, y: headY + 0.2))
                }.stroke(pink, style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
            } else if hair == 2 {
                Path { p in
                    p.move(to: CGPoint(x: x - 3.4 * dir, y: headY - 0.8))
                    p.addQuadCurve(to: CGPoint(x: x - 5.6 * dir, y: headY + 8.6), control: CGPoint(x: x - 7.4 * dir, y: headY + 2.4))
                }.stroke(Color.white.opacity(0.58), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            } else if hair == 3 {
                Circle().fill(darkFill).overlay(Circle().stroke(Color.white.opacity(0.68), lineWidth: 0.95))
                    .frame(width: 3.8, height: 3.8).position(x: x - 2.6 * dir, y: headY - 3.8)
            } else if hair == 4 {
                Path { p in
                    p.move(to: CGPoint(x: x - 4.8, y: headY + 5.5))
                    p.addQuadCurve(to: CGPoint(x: x + 4.8, y: headY + 5.5), control: CGPoint(x: x, y: headY - 6.8))
                }.stroke(Color.white.opacity(0.44), style: StrokeStyle(lineWidth: 1.0, lineCap: .round))
            }
            Path { p in
                p.move(to: CGPoint(x: x - 5.8, y: headY + 7)); p.addQuadCurve(to: CGPoint(x: x + 5.8, y: headY + 7), control: CGPoint(x: x, y: headY + 4))
                p.addLine(to: CGPoint(x: x + 7.2, y: 186)); p.addLine(to: CGPoint(x: x + 5.2, y: 206)); p.addLine(to: CGPoint(x: x + 1.5, y: 206))
                p.addLine(to: CGPoint(x: x, y: 189)); p.addLine(to: CGPoint(x: x - 1.5, y: 206)); p.addLine(to: CGPoint(x: x - 5.2, y: 206))
                p.addLine(to: CGPoint(x: x - 7.2, y: 186)); p.closeSubpath()
            }
            .fill(darkFill)
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: x - 5.8, y: headY + 7)); p.addQuadCurve(to: CGPoint(x: x + 5.8, y: headY + 7), control: CGPoint(x: x, y: headY + 4))
                    p.addLine(to: CGPoint(x: x + 7.2, y: 186)); p.addLine(to: CGPoint(x: x + 5.2, y: 206))
                    p.move(to: CGPoint(x: x - 5.8, y: headY + 7)); p.addLine(to: CGPoint(x: x - 7.2, y: 186)); p.addLine(to: CGPoint(x: x - 5.2, y: 206))
                    if pose <= 2 {
                        p.move(to: CGPoint(x: x + 4.8 * dir, y: headY + 10))
                        p.addLine(to: CGPoint(x: x + 11.0 * dir, y: py + 6.5))
                        p.addLine(to: CGPoint(x: px, y: py + 1.8))
                    } else if pose == 3 {
                        p.move(to: CGPoint(x: x + 4.8 * dir, y: headY + 10)); p.addLine(to: CGPoint(x: x + 14.8 * dir, y: headY + 6.5))
                    } else {
                        p.move(to: CGPoint(x: x + 5.0 * dir, y: headY + 10)); p.addLine(to: CGPoint(x: x + 8.4 * dir, y: headY + 17)); p.addLine(to: CGPoint(x: x + 5.2 * dir, y: headY + 22))
                    }
                }.stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
            )
            if pose == 0 || pose == 1 {
                RoundedRectangle(cornerRadius: 0.8).fill(pink.opacity(0.48)).overlay(RoundedRectangle(cornerRadius: 0.8).stroke(pink, lineWidth: 1.0))
                    .frame(width: 3.6, height: 5.8).rotationEffect(.degrees(isLeft ? 14 : -14)).position(x: px, y: py)
                Circle().fill(Color.white).frame(width: 1.4, height: 1.4).position(x: px + 0.7 * dir, y: py - 1.4).opacity(recPulse)
            } else if pose == 2 {
                RoundedRectangle(cornerRadius: 0.8).fill(pink.opacity(0.48)).overlay(RoundedRectangle(cornerRadius: 0.8).stroke(pink, lineWidth: 1.0))
                    .frame(width: 6.0, height: 3.8).rotationEffect(.degrees(isLeft ? 8 : -8)).position(x: px, y: py)
                Circle().fill(Color.white).frame(width: 1.3, height: 1.3).position(x: px + 1.4 * dir, y: py - 0.6).opacity(recPulse)
            }
            if pose == 1 || pose == 3 {
                Text("HA").font(.system(size: 4.6, weight: .black, design: .rounded))
                    .foregroundStyle(isLeft ? pink : .white)
                    .position(x: x + 5.0 * dir, y: headY - 8.0 - CGFloat(haP * 9.0))
                    .opacity(sin(haP * .pi) * env)
            }
        }
        .scaleEffect(x: sc, y: sc * lSY, anchor: UnitPoint(x: x / 320.0, y: 206.0 / 320.0))
        .rotationEffect(.degrees(lTilt), anchor: UnitPoint(x: x / 320.0, y: 206.0 / 320.0))
        .offset(y: lBob)
    }

    @ViewBuilder
    private func hallwayBayOnlookers(t: Double, env: Double, variant v: Int, recPulse: Double) -> some View {
        Group {
            if v == 0 {
                hallwayStandingPerson(t: t, env: env, isLeft: true, x: 86, sc: 1.03, pose: 0, hair: 1, recPulse: recPulse)
            } else if v == 1 {
                hallwayStandingPerson(t: t, env: env, isLeft: true, x: 83, sc: 0.94, pose: 4, hair: 4, recPulse: recPulse)
                hallwayStandingPerson(t: t, env: env, isLeft: false, x: 236, sc: 1.04, pose: 3, hair: 2, recPulse: recPulse)
                hallwayStandingPerson(t: t, env: env, isLeft: false, x: 225, sc: 0.93, pose: 2, hair: 3, recPulse: recPulse)
            } else if v == 2 {
                hallwayStandingPerson(t: t, env: env, isLeft: false, x: 226, sc: 1.02, pose: 1, hair: 3, recPulse: recPulse)
            } else if v == 3 {
                hallwayStandingPerson(t: t, env: env, isLeft: true, x: 82, sc: 0.96, pose: 3, hair: 4, recPulse: recPulse)
                hallwayStandingPerson(t: t, env: env, isLeft: true, x: 93, sc: 1.05, pose: 1, hair: 1, recPulse: recPulse)
                hallwayStandingPerson(t: t, env: env, isLeft: false, x: 233, sc: 0.95, pose: 4, hair: 2, recPulse: recPulse)
            } else if v == 4 {
                hallwayStandingPerson(t: t, env: env, isLeft: true, x: 90, sc: 0.91, pose: 2, hair: 1, recPulse: recPulse)
                hallwayStandingPerson(t: t, env: env, isLeft: false, x: 229, sc: 1.01, pose: 0, hair: 0, recPulse: recPulse)
            } else {
                hallwayStandingPerson(t: t, env: env, isLeft: true, x: 87, sc: 1.04, pose: 3, hair: 2, recPulse: recPulse)
            }
        }
        .opacity(0.86)
    }

    @ViewBuilder
    private func hallwayBayArchitecture(variant v: Int) -> some View {
        Path { p in p.move(to: CGPoint(x: 73.6, y: 206.2)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)) }
            .stroke(Color.white.opacity(0.20), style: StrokeStyle(lineWidth: 0.95, lineCap: .round))
        if v == 0 || v == 3 {
            Path { p in
                p.move(to: CGPoint(x: 122, y: 108.8)); p.addLine(to: CGPoint(x: 104, y: 206.2))
                p.addLine(to: CGPoint(x: 216, y: 206.2)); p.addLine(to: CGPoint(x: 198, y: 108.8)); p.closeSubpath()
            }.fill(pink.opacity(0.042))
            Ellipse().fill(pink.opacity(0.08)).frame(width: 68, height: 4.4).position(x: 160, y: 204.2)
            Capsule().fill(pink.opacity(0.24)).overlay(Capsule().stroke(pink.opacity(0.78), lineWidth: 1.05))
                .frame(width: 76.0, height: 3.2).position(x: 160, y: 106.8)
            Path { p in p.move(to: CGPoint(x: 106, y: 206.2)); p.addLine(to: CGPoint(x: 214, y: 206.2)) }
                .stroke(pink.opacity(0.52), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
        }
        // Left wall variety
        if v == 2 {
            Path { p in
                p.move(to: CGPoint(x: 78, y: 122)); p.addLine(to: CGPoint(x: 98, y: 131)); p.addLine(to: CGPoint(x: 98, y: 190)); p.addLine(to: CGPoint(x: 78, y: 202)); p.closeSubpath()
            }.fill(Color(red: 23.0 / 255.0, green: 18.0 / 255.0, blue: 36.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 78, y: 122)); p.addLine(to: CGPoint(x: 98, y: 131)); p.addLine(to: CGPoint(x: 98, y: 190)); p.addLine(to: CGPoint(x: 78, y: 202)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.40), lineWidth: 1.15))
            Path { p in
                p.move(to: CGPoint(x: 81.5, y: 129)); p.addLine(to: CGPoint(x: 94.5, y: 135)); p.addLine(to: CGPoint(x: 94.5, y: 153)); p.addLine(to: CGPoint(x: 81.5, y: 151)); p.closeSubpath()
            }.fill(pink.opacity(0.16)).overlay(Path { p in
                p.move(to: CGPoint(x: 81.5, y: 129)); p.addLine(to: CGPoint(x: 94.5, y: 135)); p.addLine(to: CGPoint(x: 94.5, y: 153)); p.addLine(to: CGPoint(x: 81.5, y: 151)); p.closeSubpath()
            }.stroke(pink.opacity(0.68), lineWidth: 1.0))
            Circle().fill(pink).frame(width: 2.8, height: 2.8).position(x: 94.5, y: 166)
        } else if v == 3 {
            Path { p in
                p.move(to: CGPoint(x: 73.6, y: 98.2)); p.addLine(to: CGPoint(x: 73.6, y: 206.2))
                p.move(to: CGPoint(x: 88.5, y: 107.1)); p.addLine(to: CGPoint(x: 88.5, y: 196.5))
                p.move(to: CGPoint(x: 74.8, y: 110)); p.addLine(to: CGPoint(x: 86.5, y: 116))
            }.stroke(Color.white.opacity(0.32), lineWidth: 1.15)
            Path { p in
                p.move(to: CGPoint(x: 90.5, y: 124)); p.addLine(to: CGPoint(x: 103.5, y: 130)); p.addLine(to: CGPoint(x: 103.5, y: 152)); p.addLine(to: CGPoint(x: 90.5, y: 149)); p.closeSubpath()
            }.fill(Color(red: 25.0 / 255.0, green: 17.0 / 255.0, blue: 36.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 90.5, y: 124)); p.addLine(to: CGPoint(x: 103.5, y: 130)); p.addLine(to: CGPoint(x: 103.5, y: 152)); p.addLine(to: CGPoint(x: 90.5, y: 149)); p.closeSubpath()
                }.stroke(pink.opacity(0.68), lineWidth: 1.05))
            Rectangle().fill(Color.white.opacity(0.28)).frame(width: 4.2, height: 5.4).rotationEffect(.degrees(-6)).position(x: 95, y: 134)
            Rectangle().fill(pink.opacity(0.45)).frame(width: 3.8, height: 4.8).rotationEffect(.degrees(8)).position(x: 100, y: 139)
        } else {
            Path { p in
                p.move(to: CGPoint(x: 73.6, y: 98.2)); p.addLine(to: CGPoint(x: 73.6, y: 206.2))
                p.move(to: CGPoint(x: 88.5, y: 107.1)); p.addLine(to: CGPoint(x: 88.5, y: 196.5))
                p.move(to: CGPoint(x: 74.2, y: 107.1)); p.addLine(to: CGPoint(x: 86.4, y: 113.2))
                p.move(to: CGPoint(x: 74.2, y: 112.5)); p.addLine(to: CGPoint(x: 86.4, y: 117.8))
                if v != 4 {
                    p.move(to: CGPoint(x: 89.4, y: 114.7)); p.addLine(to: CGPoint(x: 101.5, y: 120.8))
                }
            }.stroke(Color.white.opacity(0.30), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            if v == 4 {
                Path { p in
                    p.move(to: CGPoint(x: 88.5, y: 107.1)); p.addLine(to: CGPoint(x: 96.5, y: 113.5)); p.addLine(to: CGPoint(x: 96.5, y: 190.5)); p.addLine(to: CGPoint(x: 88.5, y: 196.5)); p.closeSubpath()
                }.fill(Color(red: 9.0 / 255.0, green: 7.0 / 255.0, blue: 16.0 / 255.0))
                    .overlay(Path { p in
                        p.move(to: CGPoint(x: 88.5, y: 107.1)); p.addLine(to: CGPoint(x: 96.5, y: 113.5)); p.addLine(to: CGPoint(x: 96.5, y: 190.5)); p.addLine(to: CGPoint(x: 88.5, y: 196.5)); p.closeSubpath()
                    }.stroke(pink.opacity(0.72), lineWidth: 1.1))
                RoundedRectangle(cornerRadius: 0.8).fill(pink.opacity(0.45)).overlay(RoundedRectangle(cornerRadius: 0.8).stroke(pink, lineWidth: 0.9))
                    .frame(width: 4.2, height: 5.6).position(x: 100.6, y: 144.8)
            } else {
                Path { p in
                    p.move(to: CGPoint(x: 83.7, y: 148.1)); p.addLine(to: CGPoint(x: 83.7, y: 155.7))
                    p.move(to: CGPoint(x: 98.9, y: 148.5)); p.addLine(to: CGPoint(x: 98.9, y: 154.6))
                }.stroke(pink.opacity(0.75), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            }
        }
        // Right wall variety
        if v == 5 {
            Path { p in
                p.move(to: CGPoint(x: 242, y: 122)); p.addLine(to: CGPoint(x: 222, y: 131)); p.addLine(to: CGPoint(x: 222, y: 190)); p.addLine(to: CGPoint(x: 242, y: 202)); p.closeSubpath()
            }.fill(Color(red: 23.0 / 255.0, green: 18.0 / 255.0, blue: 36.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 242, y: 122)); p.addLine(to: CGPoint(x: 222, y: 131)); p.addLine(to: CGPoint(x: 222, y: 190)); p.addLine(to: CGPoint(x: 242, y: 202)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.40), lineWidth: 1.15))
            Path { p in
                p.move(to: CGPoint(x: 238.5, y: 129)); p.addLine(to: CGPoint(x: 225.5, y: 135)); p.addLine(to: CGPoint(x: 225.5, y: 153)); p.addLine(to: CGPoint(x: 238.5, y: 151)); p.closeSubpath()
            }.fill(pink.opacity(0.16)).overlay(Path { p in
                p.move(to: CGPoint(x: 238.5, y: 129)); p.addLine(to: CGPoint(x: 225.5, y: 135)); p.addLine(to: CGPoint(x: 225.5, y: 153)); p.addLine(to: CGPoint(x: 238.5, y: 151)); p.closeSubpath()
            }.stroke(pink.opacity(0.68), lineWidth: 1.0))
            Circle().fill(pink).frame(width: 2.8, height: 2.8).position(x: 225.5, y: 166)
        } else if v == 0 {
            Path { p in
                p.move(to: CGPoint(x: 246.4, y: 98.2)); p.addLine(to: CGPoint(x: 246.4, y: 206.2))
                p.move(to: CGPoint(x: 231.5, y: 107.1)); p.addLine(to: CGPoint(x: 231.5, y: 196.5))
            }.stroke(Color.white.opacity(0.32), lineWidth: 1.15)
            Path { p in
                p.move(to: CGPoint(x: 229.5, y: 124)); p.addLine(to: CGPoint(x: 216.5, y: 130)); p.addLine(to: CGPoint(x: 216.5, y: 152)); p.addLine(to: CGPoint(x: 229.5, y: 149)); p.closeSubpath()
            }.fill(Color(red: 25.0 / 255.0, green: 17.0 / 255.0, blue: 36.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 229.5, y: 124)); p.addLine(to: CGPoint(x: 216.5, y: 130)); p.addLine(to: CGPoint(x: 216.5, y: 152)); p.addLine(to: CGPoint(x: 229.5, y: 149)); p.closeSubpath()
                }.stroke(pink.opacity(0.68), lineWidth: 1.05))
            Rectangle().fill(Color.white.opacity(0.25)).frame(width: 5.0, height: 6.4).rotationEffect(.degrees(5)).position(x: 222.5, y: 135)
        } else {
            Path { p in
                p.move(to: CGPoint(x: 246.4, y: 98.2)); p.addLine(to: CGPoint(x: 246.4, y: 206.2))
                p.move(to: CGPoint(x: 231.5, y: 107.1)); p.addLine(to: CGPoint(x: 231.5, y: 196.5))
                p.move(to: CGPoint(x: 245.8, y: 107.1)); p.addLine(to: CGPoint(x: 233.6, y: 113.2))
                p.move(to: CGPoint(x: 230.6, y: 114.7)); p.addLine(to: CGPoint(x: 218.5, y: 120.8))
            }.stroke(Color.white.opacity(0.30), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 236.3, y: 148.1)); p.addLine(to: CGPoint(x: 236.3, y: 155.7))
                p.move(to: CGPoint(x: 221.1, y: 148.5)); p.addLine(to: CGPoint(x: 221.1, y: 154.6))
            }.stroke(pink.opacity(0.75), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            if v == 1 {
                Circle().fill(Color(red: 18.0 / 255.0, green: 14.0 / 255.0, blue: 26.0 / 255.0))
                    .overlay(Circle().stroke(Color.white.opacity(0.60), lineWidth: 0.95))
                    .frame(width: 8.4, height: 8.4).position(x: 224, y: 118)
                Path { p in
                    p.move(to: CGPoint(x: 224, y: 118)); p.addLine(to: CGPoint(x: 224, y: 115.2))
                    p.move(to: CGPoint(x: 224, y: 118)); p.addLine(to: CGPoint(x: 226.4, y: 118.8))
                }.stroke(pink, style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
            }
        }
    }

    private func hallwayRecedingDepth(t: Double, env: Double) -> some View {
        let invStart = 1.0 / 3.45
        let invEnd = 1.0 / 0.405
        let walkP = syncedHallWalkProgress(t: t)
        let recPulse = 0.35 + 0.65 * (0.5 + 0.5 * sin(t * 7.5))
        return ZStack {
            ForEach(0..<6, id: \.self) { idx in
                let total = walkP + Double(idx) / 6.0
                let lap = Int(floor(total))
                let u = total - Double(lap)
                let v = ((idx + lap * 5) % 6 + 6) % 6
                let sc = CGFloat(1.0 / (invStart + u * (invEnd - invStart)))
                let op = min(1.0, u / 0.06) * min(1.0, (1.0 - u) / 0.24)
                ZStack {
                    hallwayBayArchitecture(variant: v)
                    hallwayBayOnlookers(t: t, env: env, variant: v, recPulse: recPulse)
                }
                .scaleEffect(sc, anchor: UnitPoint(x: 0.5, y: 150.0 / 320.0))
                .opacity(op)
                .zIndex(1.0 - u)
            }
        }
    }
    private func fullBleedHallwayForeground(phase ph: LockerHallwayPhase) -> some View {
        let env = Double(ph.waddleEnv)
        let bobL = CGFloat(-abs(sin(ph.waddlePhase * 1.15))) * 2.4 * ph.waddleEnv
        let bobR = CGFloat(-abs(sin(ph.waddlePhase * 1.15 + 1.2))) * 2.5 * ph.waddleEnv
        let recOn = sin(ph.waddlePhase * 1.4) > 0
        let ha1 = (ph.cycle * 2.2).truncatingRemainder(dividingBy: 1.0)
        let ha2 = (ha1 + 0.5).truncatingRemainder(dividingBy: 1.0)
        let fp = (ph.cycle * 2.0).truncatingRemainder(dividingBy: 1.0)
        let f1 = (fp > 0.14 && fp < 0.34) ? sin(((fp - 0.14) / 0.20) * .pi) : 0.0
        let fgFill = Color(red: 12.0 / 255.0, green: 12.0 / 255.0, blue: 18.0 / 255.0)

        func person(cx: CGFloat, headY: CGFloat, s: CGFloat, capDir: CGFloat = 0, ponytailLeft: Bool = false, hoodie: Bool = false) -> some View {
            let body = Path { p in
                p.move(to: CGPoint(x: cx - 18.0 * s, y: 322))
                p.addCurve(to: CGPoint(x: cx - 4.0 * s, y: headY + 9.5 * s), control1: CGPoint(x: cx - 16.0 * s, y: headY + 13.0 * s), control2: CGPoint(x: cx - 10.0 * s, y: headY + 10.5 * s))
                p.addLine(to: CGPoint(x: cx - 4.0 * s, y: headY + 6.5 * s))
                p.addCurve(to: CGPoint(x: cx, y: headY - 6.5 * s), control1: CGPoint(x: cx - 7.5 * s, y: headY + 3.5 * s), control2: CGPoint(x: cx - 7.0 * s, y: headY - 6.0 * s))
                p.addCurve(to: CGPoint(x: cx + 4.0 * s, y: headY + 6.5 * s), control1: CGPoint(x: cx + 7.0 * s, y: headY - 6.0 * s), control2: CGPoint(x: cx + 7.5 * s, y: headY + 3.5 * s))
                p.addLine(to: CGPoint(x: cx + 4.0 * s, y: headY + 9.5 * s))
                p.addCurve(to: CGPoint(x: cx + 18.0 * s, y: 322), control1: CGPoint(x: cx + 10.0 * s, y: headY + 10.5 * s), control2: CGPoint(x: cx + 16.0 * s, y: headY + 13.0 * s))
                p.closeSubpath()
            }
            return ZStack {
                body.fill(fgFill)
                body.stroke(Color.white.opacity(0.60), style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
                if capDir != 0 {
                    Path { p in
                        p.move(to: CGPoint(x: cx + capDir * 4.5 * s, y: headY - 3.0 * s))
                        p.addLine(to: CGPoint(x: cx + capDir * 10.5 * s, y: headY - 1.0 * s))
                        p.addLine(to: CGPoint(x: cx + capDir * 4.5 * s, y: headY + 0.5 * s))
                    }.stroke(pink.opacity(0.78), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                }
                if ponytailLeft {
                    Path { p in
                        p.move(to: CGPoint(x: cx - 5.5 * s, y: headY - 1.0 * s))
                        p.addQuadCurve(to: CGPoint(x: cx - 8.5 * s, y: headY + 8.5 * s), control: CGPoint(x: cx - 10.5 * s, y: headY + 2.5 * s))
                    }.stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                }
                if hoodie {
                    Path { p in
                        p.move(to: CGPoint(x: cx - 8.0 * s, y: headY + 10.0 * s))
                        p.addQuadCurve(to: CGPoint(x: cx + 8.0 * s, y: headY + 10.0 * s), control: CGPoint(x: cx, y: headY + 15.0 * s))
                    }.stroke(pink.opacity(0.55), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
                }
            }
        }

        return ZStack {
            ZStack {
                person(cx: 98, headY: 274, s: 1.38, hoodie: true)
                Path { p in p.move(to: CGPoint(x: 111, y: 296)); p.addLine(to: CGPoint(x: 120, y: 282)); p.addLine(to: CGPoint(x: 127, y: 271)) }
                    .stroke(Color.white.opacity(0.70), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                person(cx: 136, headY: 278, s: 1.30, ponytailLeft: true)
                Path { p in p.move(to: CGPoint(x: 122, y: 299)); p.addLine(to: CGPoint(x: 123, y: 283)); p.addLine(to: CGPoint(x: 126, y: 271)) }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                Path { p in p.move(to: CGPoint(x: 125, y: 262)); p.addLine(to: CGPoint(x: 140, y: 252)); p.addLine(to: CGPoint(x: 142, y: 270)); p.closeSubpath() }
                    .fill(pink.opacity(0.14))
                RoundedRectangle(cornerRadius: 1.2).fill(fgFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.2).fill(pink.opacity(0.48)))
                    .overlay(RoundedRectangle(cornerRadius: 1.2).stroke(pink, lineWidth: 1.25))
                    .overlay(Circle().fill(Color.white.opacity(recOn ? 0.95 : 0.25)).frame(width: 2.0, height: 2.0).offset(x: 1.2, y: -2.6))
                    .frame(width: 6.6, height: 10.8).rotationEffect(.degrees(12)).position(x: 126, y: 266)
            }
            .offset(y: bobL)

            ZStack {
                person(cx: 184, headY: 278, s: 1.30)
                Path { p in
                    p.move(to: CGPoint(x: 170, y: 299)); p.addLine(to: CGPoint(x: 177, y: 283)); p.addLine(to: CGPoint(x: 184, y: 270))
                    p.move(to: CGPoint(x: 201, y: 299)); p.addLine(to: CGPoint(x: 197, y: 283)); p.addLine(to: CGPoint(x: 194, y: 270))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                Path { p in p.move(to: CGPoint(x: 184, y: 261)); p.addLine(to: CGPoint(x: 196, y: 261)); p.addLine(to: CGPoint(x: 202, y: 246)); p.addLine(to: CGPoint(x: 178, y: 246)); p.closeSubpath() }
                    .fill(pink.opacity(0.13))
                RoundedRectangle(cornerRadius: 1.2).fill(fgFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.2).fill(pink.opacity(0.48)))
                    .overlay(RoundedRectangle(cornerRadius: 1.2).stroke(pink, lineWidth: 1.25))
                    .overlay(Circle().fill(Color.white.opacity(recOn ? 0.95 : 0.25)).frame(width: 2.0, height: 2.0).offset(x: 2.6, y: -1.4))
                    .frame(width: 11.2, height: 7.0).rotationEffect(.degrees(-10)).position(x: 190, y: 265)
                person(cx: 222, headY: 274, s: 1.38, capDir: -1)
                Path { p in p.move(to: CGPoint(x: 207, y: 297)); p.addLine(to: CGPoint(x: 200, y: 284)); p.addLine(to: CGPoint(x: 196, y: 276)) }
                    .stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            }
            .offset(y: bobR)

            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 110, y: 262 - CGFloat(ha1 * 13.0)).opacity(env * sin(ha1 * .pi))
            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 210, y: 266 - CGFloat(ha2 * 13.0)).opacity(env * sin(ha2 * .pi))
            Image(systemName: "sparkle").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .position(x: 126, y: 262).scaleEffect(0.3 + 0.85 * f1).opacity(env * f1)
        }
    }

    private func lockersBackdrop(phase ph: LockerHallwayPhase) -> some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 46, y: 6.5)); p.addLine(to: CGPoint(x: 74, y: 6.5))
                p.move(to: CGPoint(x: 51, y: 14)); p.addLine(to: CGPoint(x: 69, y: 14))
            }
            .stroke(pink.opacity(0.75), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 2, y: 148)); p.addLine(to: CGPoint(x: 118, y: 148))
                p.move(to: CGPoint(x: 37, y: 142)); p.addLine(to: CGPoint(x: 83, y: 142))
                p.move(to: CGPoint(x: 3, y: 16)); p.addLine(to: CGPoint(x: 37, y: 26))
                p.move(to: CGPoint(x: 3, y: 148)); p.addLine(to: CGPoint(x: 37, y: 142))
                p.move(to: CGPoint(x: 3, y: 16)); p.addLine(to: CGPoint(x: 3, y: 148))
                p.move(to: CGPoint(x: 15, y: 19.5)); p.addLine(to: CGPoint(x: 15, y: 146))
                p.move(to: CGPoint(x: 27, y: 23)); p.addLine(to: CGPoint(x: 27, y: 144))
                p.move(to: CGPoint(x: 37, y: 26)); p.addLine(to: CGPoint(x: 37, y: 142))
                p.move(to: CGPoint(x: 117, y: 16)); p.addLine(to: CGPoint(x: 83, y: 26))
                p.move(to: CGPoint(x: 117, y: 148)); p.addLine(to: CGPoint(x: 83, y: 142))
                p.move(to: CGPoint(x: 117, y: 16)); p.addLine(to: CGPoint(x: 117, y: 148))
                p.move(to: CGPoint(x: 105, y: 19.5)); p.addLine(to: CGPoint(x: 105, y: 146))
                p.move(to: CGPoint(x: 93, y: 23)); p.addLine(to: CGPoint(x: 93, y: 144))
                p.move(to: CGPoint(x: 83, y: 26)); p.addLine(to: CGPoint(x: 83, y: 142))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))

            Path { p in
                p.move(to: CGPoint(x: 37, y: 142)); p.addLine(to: CGPoint(x: 10, y: 162))
                p.move(to: CGPoint(x: 50, y: 142)); p.addLine(to: CGPoint(x: 38, y: 162))
                p.move(to: CGPoint(x: 70, y: 142)); p.addLine(to: CGPoint(x: 82, y: 162))
                p.move(to: CGPoint(x: 83, y: 142)); p.addLine(to: CGPoint(x: 110, y: 162))
                for (x1, y1, x2, y2) in [
                    (5.5, 23.0, 12.5, 24.8), (5.5, 26.5, 12.5, 28.3), (5.5, 30.0, 12.5, 31.8),
                    (17.5, 26.5, 24.5, 28.2), (17.5, 29.8, 24.5, 31.5), (17.5, 33.1, 24.5, 34.8),
                    (29.2, 30.2, 35.0, 31.6), (29.2, 33.2, 35.0, 34.6),
                    (114.5, 23.0, 107.5, 24.8), (114.5, 26.5, 107.5, 28.3), (114.5, 30.0, 107.5, 31.8),
                    (102.5, 26.5, 95.5, 28.2), (102.5, 29.8, 95.5, 31.5), (102.5, 33.1, 95.5, 34.8),
                    (90.8, 30.2, 85.0, 31.6), (90.8, 33.2, 85.0, 34.6)
                ] {
                    p.move(to: CGPoint(x: x1, y: y1)); p.addLine(to: CGPoint(x: x2, y: y2))
                }
            }
            .stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 0.95, lineCap: .round))

            // Floor seams sweep backward (bottom -> horizon) under her shoes as she waddles forward
            if ph.waddleEnv > 0.01 {
                ForEach(Array([ph.floorPass1, ph.floorPass2].enumerated()), id: \.offset) { _, fp in
                    let back = 1.0 - fp
                    let y = 143.0 + back * 18.0
                    let halfW = 23.0 + back * 25.5
                    let alpha = Double(min(1.0, fp * 4.0) * min(1.0, back * 3.0) * 0.72 * ph.waddleEnv)
                    Path { p in
                        p.move(to: CGPoint(x: 60.0 - halfW, y: y))
                        p.addLine(to: CGPoint(x: 60.0 + halfW, y: y))
                    }
                    .stroke(Color.white.opacity(alpha), lineWidth: 1.0)
                }
            }

            Path { p in
                for (x, y1, y2) in [
                    (12.6, 74.0, 81.0), (24.6, 76.0, 82.0), (35.0, 78.0, 83.0),
                    (107.4, 74.0, 81.0), (95.4, 76.0, 82.0), (85.0, 78.0, 83.0)
                ] {
                    p.move(to: CGPoint(x: x, y: y1)); p.addLine(to: CGPoint(x: x, y: y2))
                }
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
        }
        .scaleEffect(ph.hallScale, anchor: UnitPoint(x: 0.5, y: 84.0 / 164.0))
        .compositingGroup()
        .opacity(0.32)
    }

    private func bystanderStudents(phase ph: LockerHallwayPhase) -> some View {
        let passInward = ph.hallProgress * 6.8
        let passUp = -ph.hallProgress * 4.2
        let crowdScale = 1.0 - ph.hallProgress * 0.12
        return ZStack {
            ZStack {
                Circle().fill(darkFill).overlay(Circle().stroke(Color(white: 0.85), lineWidth: 1.25))
                    .frame(width: 7.2, height: 7.2).position(x: 31.5, y: 52)
                Path { p in
                    p.move(to: CGPoint(x: 26.5, y: 58))
                    p.addCurve(to: CGPoint(x: 36.2, y: 59.0), control1: CGPoint(x: 27.8, y: 56.2), control2: CGPoint(x: 35.2, y: 56.2))
                    p.addLine(to: CGPoint(x: 37.2, y: 76)); p.addLine(to: CGPoint(x: 35.2, y: 104)); p.addLine(to: CGPoint(x: 34.6, y: 138))
                    p.move(to: CGPoint(x: 26.5, y: 58)); p.addLine(to: CGPoint(x: 25.5, y: 84)); p.addLine(to: CGPoint(x: 27.5, y: 138))
                    p.move(to: CGPoint(x: 35.8, y: 62)); p.addLine(to: CGPoint(x: 40.5, y: 67))
                }
                .stroke(Color(white: 0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
                Circle().fill(darkFill).overlay(Circle().stroke(Color.white, lineWidth: 1.45))
                    .frame(width: 9.0, height: 9.0).position(x: 15.5, y: 45.5)
                leftStudentPath.fill(darkFill.opacity(0.76))
                leftStudentPath.stroke(Color.white, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                RoundedRectangle(cornerRadius: 1.0).fill(pink.opacity(0.35))
                    .overlay(RoundedRectangle(cornerRadius: 1.0).stroke(pink, lineWidth: 1.2))
                    .frame(width: 4.4, height: 7.4).rotationEffect(.degrees(14)).position(x: 29.8, y: 56.1)
                Circle().fill(Color.white).frame(width: 3.6, height: 3.6)
                    .position(x: 31.0, y: 53.6).opacity(ph.phoneFlash)
            }
            .frame(width: 120, height: 164)
            .scaleEffect(crowdScale, anchor: UnitPoint(x: 20.0 / 120.0, y: 144.0 / 164.0))
            .offset(x: passInward, y: passUp)

            ZStack {
                Circle().fill(darkFill).overlay(Circle().stroke(Color(white: 0.85), lineWidth: 1.25))
                    .frame(width: 7.2, height: 7.2).position(x: 88.5, y: 52)
                Path { p in
                    p.move(to: CGPoint(x: 93.5, y: 58))
                    p.addCurve(to: CGPoint(x: 83.8, y: 59.0), control1: CGPoint(x: 92.2, y: 56.2), control2: CGPoint(x: 84.8, y: 56.2))
                    p.addLine(to: CGPoint(x: 82.8, y: 76)); p.addLine(to: CGPoint(x: 84.8, y: 104)); p.addLine(to: CGPoint(x: 85.4, y: 138))
                    p.move(to: CGPoint(x: 93.5, y: 58)); p.addLine(to: CGPoint(x: 94.5, y: 84)); p.addLine(to: CGPoint(x: 92.5, y: 138))
                    p.move(to: CGPoint(x: 84.2, y: 62)); p.addLine(to: CGPoint(x: 81.0, y: 56.5))
                }
                .stroke(Color(white: 0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round))
                Circle().fill(darkFill).overlay(Circle().stroke(Color.white, lineWidth: 1.45))
                    .frame(width: 9.0, height: 9.0).position(x: 104.5, y: 45.5)
                rightStudentPath.fill(darkFill.opacity(0.76))
                rightStudentPath.stroke(Color.white, style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                RoundedRectangle(cornerRadius: 1.0).fill(pink.opacity(0.35))
                    .overlay(RoundedRectangle(cornerRadius: 1.0).stroke(pink, lineWidth: 1.2))
                    .frame(width: 4.4, height: 7.4).rotationEffect(.degrees(-14)).position(x: 90.2, y: 56.1)
                Circle().fill(Color.white).frame(width: 3.6, height: 3.6)
                    .position(x: 89.0, y: 53.6).opacity(ph.phoneFlash)
            }
            .frame(width: 120, height: 164)
            .scaleEffect(crowdScale, anchor: UnitPoint(x: 100.0 / 120.0, y: 144.0 / 164.0))
            .offset(x: -passInward, y: passUp)
        }
        .compositingGroup()
        .opacity(0.38)
    }

    private var leftStudentPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 8.0, y: 54.5))
            p.addCurve(to: CGPoint(x: 22.8, y: 54.8), control1: CGPoint(x: 10.0, y: 51.4), control2: CGPoint(x: 20.5, y: 51.4))
            p.addLine(to: CGPoint(x: 24.5, y: 64.0)); p.addLine(to: CGPoint(x: 29.6, y: 58.6)); p.addLine(to: CGPoint(x: 27.8, y: 64.5))
            p.addLine(to: CGPoint(x: 23.4, y: 71.0)); p.addLine(to: CGPoint(x: 22.2, y: 106)); p.addLine(to: CGPoint(x: 23.0, y: 147))
            p.addLine(to: CGPoint(x: 17.6, y: 147)); p.addLine(to: CGPoint(x: 15.6, y: 108)); p.addLine(to: CGPoint(x: 13.4, y: 147))
            p.addLine(to: CGPoint(x: 8.2, y: 147)); p.addLine(to: CGPoint(x: 9.2, y: 104)); p.addLine(to: CGPoint(x: 7.2, y: 74))
            p.closeSubpath()
        }
    }

    private var rightStudentPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 112.0, y: 54.5))
            p.addCurve(to: CGPoint(x: 97.2, y: 54.8), control1: CGPoint(x: 110.0, y: 51.4), control2: CGPoint(x: 99.5, y: 51.4))
            p.addLine(to: CGPoint(x: 95.5, y: 64.0)); p.addLine(to: CGPoint(x: 90.4, y: 58.6)); p.addLine(to: CGPoint(x: 92.2, y: 64.5))
            p.addLine(to: CGPoint(x: 96.6, y: 71.0)); p.addLine(to: CGPoint(x: 97.8, y: 106)); p.addLine(to: CGPoint(x: 97.0, y: 147))
            p.addLine(to: CGPoint(x: 102.4, y: 147)); p.addLine(to: CGPoint(x: 104.4, y: 108)); p.addLine(to: CGPoint(x: 106.6, y: 147))
            p.addLine(to: CGPoint(x: 111.8, y: 147)); p.addLine(to: CGPoint(x: 110.8, y: 104)); p.addLine(to: CGPoint(x: 112.8, y: 74))
            p.closeSubpath()
        }
    }

    private func yankStreaks(phase ph: LockerHallwayPhase) -> some View {
        Path { p in
            p.move(to: CGPoint(x: 33.5, y: 76)); p.addLine(to: CGPoint(x: 33.5, y: 104))
            p.move(to: CGPoint(x: 30.2, y: 99)); p.addLine(to: CGPoint(x: 33.5, y: 105)); p.addLine(to: CGPoint(x: 36.8, y: 99))
            p.move(to: CGPoint(x: 86.5, y: 76)); p.addLine(to: CGPoint(x: 86.5, y: 104))
            p.move(to: CGPoint(x: 83.2, y: 99)); p.addLine(to: CGPoint(x: 86.5, y: 105)); p.addLine(to: CGPoint(x: 89.8, y: 99))
        }
        .stroke(pink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
        .offset(y: ph.yankFxY)
        .opacity(ph.yankFxOpacity)
    }

    private var leftPigtailPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 53.4, y: 21.6))
            p.addCurve(to: CGPoint(x: 43.8, y: 36.0), control1: CGPoint(x: 45.2, y: 20.6), control2: CGPoint(x: 41.8, y: 28.4))
            p.addCurve(to: CGPoint(x: 39.2, y: 47.8), control1: CGPoint(x: 44.8, y: 40.6), control2: CGPoint(x: 41.8, y: 45.2))
            p.addCurve(to: CGPoint(x: 47.6, y: 39.8), control1: CGPoint(x: 42.8, y: 48.2), control2: CGPoint(x: 46.8, y: 45.0))
            p.addCurve(to: CGPoint(x: 53.0, y: 23.4), control1: CGPoint(x: 48.4, y: 34.4), control2: CGPoint(x: 48.2, y: 26.8))
            p.closeSubpath()
        }
    }

    private var rightPigtailPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 66.6, y: 21.6))
            p.addCurve(to: CGPoint(x: 76.2, y: 36.0), control1: CGPoint(x: 74.8, y: 20.6), control2: CGPoint(x: 78.2, y: 28.4))
            p.addCurve(to: CGPoint(x: 80.8, y: 47.8), control1: CGPoint(x: 75.2, y: 40.6), control2: CGPoint(x: 78.2, y: 45.2))
            p.addCurve(to: CGPoint(x: 72.4, y: 39.8), control1: CGPoint(x: 77.2, y: 48.2), control2: CGPoint(x: 73.2, y: 45.0))
            p.addCurve(to: CGPoint(x: 67.0, y: 23.4), control1: CGPoint(x: 71.6, y: 34.4), control2: CGPoint(x: 71.8, y: 26.8))
            p.closeSubpath()
        }
    }

    private func womanSilhouette(phase ph: LockerHallwayPhase, sway: CGFloat) -> some View {
        let leftLift = max(0, -sway)
        let rightLift = max(0, sway)
        let pigtailDeg = Double(-sway) * 13.0

        return ZStack {
            ZStack {
                leftPigtailPath.fill(darkFill.opacity(0.75))
                leftPigtailPath.stroke(Color.white, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 120, height: 164)
            .rotationEffect(.degrees(pigtailDeg), anchor: UnitPoint(x: 53.4 / 120.0, y: 21.6 / 164.0))

            ZStack {
                rightPigtailPath.fill(darkFill.opacity(0.75))
                rightPigtailPath.stroke(Color.white, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 120, height: 164)
            .rotationEffect(.degrees(-pigtailDeg), anchor: UnitPoint(x: 66.6 / 120.0, y: 21.6 / 164.0))

            Path { p in
                p.move(to: CGPoint(x: 54.2, y: 23.6))
                p.addCurve(to: CGPoint(x: 65.8, y: 23.6), control1: CGPoint(x: 54.2, y: 16.0), control2: CGPoint(x: 65.8, y: 16.0))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 54.6, y: 24.2))
                p.addCurve(to: CGPoint(x: 65.4, y: 24.2), control1: CGPoint(x: 54.6, y: 17.8), control2: CGPoint(x: 65.4, y: 17.8))
                p.addCurve(to: CGPoint(x: 60, y: 32.0), control1: CGPoint(x: 65.4, y: 29.2), control2: CGPoint(x: 63.0, y: 32.0))
                p.addCurve(to: CGPoint(x: 54.6, y: 24.2), control1: CGPoint(x: 57.0, y: 32.0), control2: CGPoint(x: 54.6, y: 29.2))
                p.closeSubpath()
            }
            .fill(darkFill.opacity(0.72))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 54.6, y: 24.2))
                    p.addCurve(to: CGPoint(x: 65.4, y: 24.2), control1: CGPoint(x: 54.6, y: 17.8), control2: CGPoint(x: 65.4, y: 17.8))
                    p.addCurve(to: CGPoint(x: 60, y: 32.0), control1: CGPoint(x: 65.4, y: 29.2), control2: CGPoint(x: 63.0, y: 32.0))
                    p.addCurve(to: CGPoint(x: 54.6, y: 24.2), control1: CGPoint(x: 57.0, y: 32.0), control2: CGPoint(x: 54.6, y: 29.2))
                    p.closeSubpath()
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
            )

            Path { p in
                p.move(to: CGPoint(x: 54.9, y: 22.3))
                p.addQuadCurve(to: CGPoint(x: 60.4, y: 20.9), control: CGPoint(x: 58.2, y: 24.3))
                p.addQuadCurve(to: CGPoint(x: 65.1, y: 22.3), control: CGPoint(x: 62.8, y: 24.1))
            }
            .stroke(Color(white: 0.90), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

            // Upper torso down to knees (arms tucked cleanly behind her waist, handcuffed behind back)
            Path { p in
                p.move(to: CGPoint(x: 57.2, y: 31.6))
                p.addCurve(to: CGPoint(x: 47.0, y: 36.2), control1: CGPoint(x: 55.2, y: 34.4), control2: CGPoint(x: 51.6, y: 35.6))
                p.addCurve(to: CGPoint(x: 41.6, y: 54.6), control1: CGPoint(x: 43.2, y: 41.8), control2: CGPoint(x: 40.8, y: 48.8))
                p.addCurve(to: CGPoint(x: 50.2, y: 65.8), control1: CGPoint(x: 42.4, y: 59.4), control2: CGPoint(x: 45.8, y: 63.2))
                p.move(to: CGPoint(x: 47.3, y: 43.6))
                p.addCurve(to: CGPoint(x: 46.2, y: 55.6), control1: CGPoint(x: 45.5, y: 48.4), control2: CGPoint(x: 45.2, y: 52.8))
                p.addCurve(to: CGPoint(x: 49.9, y: 61.8), control1: CGPoint(x: 47.2, y: 58.2), control2: CGPoint(x: 48.6, y: 60.4))
                p.move(to: CGPoint(x: 47.0, y: 43.2))
                p.addCurve(to: CGPoint(x: 50.4, y: 67.5), control1: CGPoint(x: 47.8, y: 51.6), control2: CGPoint(x: 50.6, y: 60.2))
                p.addCurve(to: CGPoint(x: 38.0, y: 87.0), control1: CGPoint(x: 45.2, y: 73.6), control2: CGPoint(x: 38.0, y: 79.4))
                p.addCurve(to: CGPoint(x: 45.6, y: 116.5), control1: CGPoint(x: 38.0, y: 97.2), control2: CGPoint(x: 41.4, y: 107.2))

                p.move(to: CGPoint(x: 62.8, y: 31.6))
                p.addCurve(to: CGPoint(x: 73.0, y: 36.2), control1: CGPoint(x: 64.8, y: 34.4), control2: CGPoint(x: 68.4, y: 35.6))
                p.addCurve(to: CGPoint(x: 78.4, y: 54.6), control1: CGPoint(x: 76.8, y: 41.8), control2: CGPoint(x: 79.2, y: 48.8))
                p.addCurve(to: CGPoint(x: 69.8, y: 65.8), control1: CGPoint(x: 77.6, y: 59.4), control2: CGPoint(x: 74.2, y: 63.2))
                p.move(to: CGPoint(x: 72.7, y: 43.6))
                p.addCurve(to: CGPoint(x: 73.8, y: 55.6), control1: CGPoint(x: 74.5, y: 48.4), control2: CGPoint(x: 74.8, y: 52.8))
                p.addCurve(to: CGPoint(x: 70.1, y: 61.8), control1: CGPoint(x: 72.8, y: 58.2), control2: CGPoint(x: 71.4, y: 60.4))
                p.move(to: CGPoint(x: 73.0, y: 43.2))
                p.addCurve(to: CGPoint(x: 69.6, y: 67.5), control1: CGPoint(x: 72.2, y: 51.6), control2: CGPoint(x: 69.4, y: 60.2))
                p.addCurve(to: CGPoint(x: 82.0, y: 87.0), control1: CGPoint(x: 74.8, y: 73.6), control2: CGPoint(x: 82.0, y: 79.4))
                p.addCurve(to: CGPoint(x: 74.4, y: 116.5), control1: CGPoint(x: 82.0, y: 97.2), control2: CGPoint(x: 78.6, y: 107.2))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            Circle().fill(Color.white).frame(width: 2.3, height: 2.3).position(x: 60, y: 71.2)

            Path { p in
                p.move(to: CGPoint(x: 50.5, y: 79.2))
                p.addCurve(to: CGPoint(x: 58.2, y: 91.0), control1: CGPoint(x: 53.4, y: 83.4), control2: CGPoint(x: 55.8, y: 87.2))
                p.move(to: CGPoint(x: 69.5, y: 79.2))
                p.addCurve(to: CGPoint(x: 61.8, y: 91.0), control1: CGPoint(x: 66.6, y: 83.4), control2: CGPoint(x: 64.2, y: 87.2))
                p.move(to: CGPoint(x: 60, y: 87.0)); p.addLine(to: CGPoint(x: 60, y: 91.0))
            }
            .stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 58.2, y: 91.0))
                p.addQuadCurve(to: CGPoint(x: 61.8, y: 91.0), control: CGPoint(x: 60, y: 92.7))
                p.move(to: CGPoint(x: 58.2, y: 91.0))
                p.addCurve(to: CGPoint(x: 55.2, y: 116.5), control1: CGPoint(x: 56.2, y: 100.6), control2: CGPoint(x: 55.4, y: 109.2))
                p.move(to: CGPoint(x: 61.8, y: 91.0))
                p.addCurve(to: CGPoint(x: 64.8, y: 116.5), control1: CGPoint(x: 63.8, y: 100.6), control2: CGPoint(x: 64.6, y: 109.2))
            }
            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

            // Independent left lower leg & shoe
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 45.6, y: 116.5))
                    p.addCurve(to: CGPoint(x: 48.4, y: 152.2), control1: CGPoint(x: 44.6, y: 128.0), control2: CGPoint(x: 46.2, y: 140.4))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 55.2, y: 116.5))
                    p.addCurve(to: CGPoint(x: 53.8, y: 152.2), control1: CGPoint(x: 56.2, y: 128.0), control2: CGPoint(x: 55.2, y: 140.4))
                }
                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                Capsule().fill(darkFill).overlay(Capsule().stroke(Color.white, lineWidth: 1.45))
                    .frame(width: 7.4, height: 5.4).position(x: 50.8, y: 155.0)
            }
            .offset(x: leftLift * 1.4, y: -leftLift * 3.0)
            .rotationEffect(.degrees(Double(-leftLift) * 4.0), anchor: UnitPoint(x: 50.5 / 120.0, y: 116.0 / 164.0))

            // Independent right lower leg & shoe
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 74.4, y: 116.5))
                    p.addCurve(to: CGPoint(x: 71.6, y: 152.2), control1: CGPoint(x: 75.4, y: 128.0), control2: CGPoint(x: 73.8, y: 140.4))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 64.8, y: 116.5))
                    p.addCurve(to: CGPoint(x: 66.2, y: 152.2), control1: CGPoint(x: 63.8, y: 128.0), control2: CGPoint(x: 64.8, y: 140.4))
                }
                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                Capsule().fill(darkFill).overlay(Capsule().stroke(Color.white, lineWidth: 1.45))
                    .frame(width: 7.4, height: 5.4).position(x: 69.2, y: 155.0)
            }
            .offset(x: -rightLift * 1.4, y: -rightLift * 3.0)
            .rotationEffect(.degrees(Double(rightLift) * 4.0), anchor: UnitPoint(x: 69.5 / 120.0, y: 116.0 / 164.0))
        }
        .compositingGroup()
        .opacity(0.54)
    }

    private var pigtailScrunchies: some View {
        ZStack {
            Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 53.4, y: 21.6)
            Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 66.6, y: 21.6)
            Path { p in
                p.move(to: CGPoint(x: 52.8, y: 23.4)); p.addLine(to: CGPoint(x: 50.6, y: 26.2))
                p.move(to: CGPoint(x: 67.2, y: 23.4)); p.addLine(to: CGPoint(x: 69.4, y: 26.2))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
        }
    }

    private func lockerBlush(opacity: Double) -> some View {
        ZStack {
            Ellipse().fill(pink.opacity(0.58)).frame(width: 4.1, height: 2.2).position(x: 57.0, y: 25.8)
            Ellipse().fill(pink.opacity(0.58)).frame(width: 4.1, height: 2.2).position(x: 63.0, y: 25.8)
        }
        .opacity(opacity)
    }

    private var shirtBodyPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 55.0, y: 33.4))
            p.addQuadCurve(to: CGPoint(x: 65.0, y: 33.4), control: CGPoint(x: 60, y: 39.2))
            p.addLine(to: CGPoint(x: 73.2, y: 35.4))
            p.addCurve(to: CGPoint(x: 79.4, y: 53.0), control1: CGPoint(x: 77.6, y: 40.6), control2: CGPoint(x: 80.2, y: 47.4))
            p.addCurve(to: CGPoint(x: 83.8, y: 40.6), control1: CGPoint(x: 81.6, y: 49.4), control2: CGPoint(x: 83.2, y: 44.8))
            p.addLine(to: CGPoint(x: 79.0, y: 39.8))
            p.addCurve(to: CGPoint(x: 75.8, y: 47.4), control1: CGPoint(x: 78.2, y: 43.2), control2: CGPoint(x: 77.2, y: 45.8))
            p.addCurve(to: CGPoint(x: 73.2, y: 42.6), control1: CGPoint(x: 75.2, y: 44.4), control2: CGPoint(x: 74.4, y: 42.6))
            p.addCurve(to: CGPoint(x: 72.4, y: 60.8), control1: CGPoint(x: 75.6, y: 49.2), control2: CGPoint(x: 76.2, y: 55.6))
            p.addQuadCurve(to: CGPoint(x: 60, y: 61.6), control: CGPoint(x: 66.2, y: 62.0))
            p.addQuadCurve(to: CGPoint(x: 47.6, y: 60.8), control: CGPoint(x: 53.8, y: 62.0))
            p.addCurve(to: CGPoint(x: 46.8, y: 42.6), control1: CGPoint(x: 43.8, y: 55.6), control2: CGPoint(x: 44.4, y: 49.2))
            p.addCurve(to: CGPoint(x: 44.2, y: 47.4), control1: CGPoint(x: 45.6, y: 42.6), control2: CGPoint(x: 44.8, y: 44.4))
            p.addCurve(to: CGPoint(x: 41.0, y: 39.8), control1: CGPoint(x: 42.8, y: 45.8), control2: CGPoint(x: 41.8, y: 43.2))
            p.addLine(to: CGPoint(x: 36.2, y: 40.6))
            p.addCurve(to: CGPoint(x: 40.6, y: 53.0), control1: CGPoint(x: 36.8, y: 44.8), control2: CGPoint(x: 38.4, y: 49.4))
            p.addCurve(to: CGPoint(x: 46.8, y: 35.4), control1: CGPoint(x: 39.8, y: 47.4), control2: CGPoint(x: 42.4, y: 40.6))
            p.closeSubpath()
        }
    }

    private var shirtTailsPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 58.4, y: 63.2)); p.addLine(to: CGPoint(x: 53.8, y: 69.2))
            p.addLine(to: CGPoint(x: 57.5, y: 68.4)); p.addLine(to: CGPoint(x: 59.6, y: 63.6)); p.closeSubpath()
            p.move(to: CGPoint(x: 61.6, y: 63.2)); p.addLine(to: CGPoint(x: 66.2, y: 69.2))
            p.addLine(to: CGPoint(x: 62.5, y: 68.4)); p.addLine(to: CGPoint(x: 60.4, y: 63.6)); p.closeSubpath()
        }
    }

    private func knottedLongSleeveShirt(phase ph: LockerHallwayPhase, sway: CGFloat) -> some View {
        let cups = Path { p in
            p.move(to: CGPoint(x: 51.0, y: 44.6))
            p.addCurve(to: CGPoint(x: 46.8, y: 56.6), control1: CGPoint(x: 46.4, y: 47.0), control2: CGPoint(x: 44.4, y: 52.2))
            p.addQuadCurve(to: CGPoint(x: 59.0, y: 54.2), control: CGPoint(x: 53.0, y: 59.0))
            p.addCurve(to: CGPoint(x: 51.0, y: 44.6), control1: CGPoint(x: 57.8, y: 49.4), control2: CGPoint(x: 54.8, y: 46.0))
            p.closeSubpath()

            p.move(to: CGPoint(x: 69.0, y: 44.6))
            p.addCurve(to: CGPoint(x: 73.2, y: 56.6), control1: CGPoint(x: 73.6, y: 47.0), control2: CGPoint(x: 75.6, y: 52.2))
            p.addQuadCurve(to: CGPoint(x: 61.0, y: 54.2), control: CGPoint(x: 67.0, y: 59.0))
            p.addCurve(to: CGPoint(x: 69.0, y: 44.6), control1: CGPoint(x: 62.2, y: 49.4), control2: CGPoint(x: 65.2, y: 46.0))
            p.closeSubpath()
        }
        let cuffs = Path { p in
            p.move(to: CGPoint(x: 46.0, y: 62.6)); p.addLine(to: CGPoint(x: 49.2, y: 60.0))
            p.addLine(to: CGPoint(x: 50.1, y: 62.1)); p.addLine(to: CGPoint(x: 47.2, y: 64.5)); p.closeSubpath()
            p.move(to: CGPoint(x: 74.0, y: 62.6)); p.addLine(to: CGPoint(x: 70.8, y: 60.0))
            p.addLine(to: CGPoint(x: 69.9, y: 62.1)); p.addLine(to: CGPoint(x: 72.8, y: 64.5)); p.closeSubpath()
        }
        let yankJiggle: CGFloat = (ph.cycle > 0.13 && ph.cycle < 0.27)
            ? CGFloat(sin(((ph.cycle - 0.13) / 0.14) * .pi * 2.0)) * 2.1
            : 0.0
        let stepJiggle = -abs(CGFloat(sin(ph.waddlePhase * 2.0))) * 1.4 * ph.waddleEnv
        let braJiggleY = yankJiggle + stepJiggle        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 50.4, y: 35.2)); p.addLine(to: CGPoint(x: 51.0, y: 44.6))
                p.move(to: CGPoint(x: 69.6, y: 35.2)); p.addLine(to: CGPoint(x: 69.0, y: 44.6))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))

            cups.fill(darkFill.opacity(0.92))
            cups.fill(pink.opacity(0.34))
            cups.stroke(pink, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))

            Path { p in
                p.move(to: CGPoint(x: 46.8, y: 56.6))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: 56.4), control: CGPoint(x: 53.2, y: 59.2))
                p.addQuadCurve(to: CGPoint(x: 73.2, y: 56.6), control: CGPoint(x: 66.8, y: 59.2))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.85, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 51.4, y: 46.2))
                p.addCurve(to: CGPoint(x: 57.6, y: 53.6), control1: CGPoint(x: 54.2, y: 47.6), control2: CGPoint(x: 56.4, y: 50.2))
                p.move(to: CGPoint(x: 68.6, y: 46.2))
                p.addCurve(to: CGPoint(x: 62.4, y: 53.6), control1: CGPoint(x: 65.8, y: 47.6), control2: CGPoint(x: 63.6, y: 50.2))
            }
            .stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))

            ZStack {
                Circle().fill(darkFill).overlay(Circle().stroke(pink, lineWidth: 1.4))
                    .frame(width: 2.9, height: 2.9).position(x: 60, y: 55.2)
                Path { p in
                    p.move(to: CGPoint(x: 58.8, y: 55.6)); p.addLine(to: CGPoint(x: 57.2, y: 58.2))
                    p.move(to: CGPoint(x: 61.2, y: 55.6)); p.addLine(to: CGPoint(x: 62.8, y: 58.2))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            }
            .rotationEffect(.degrees(Double(sway) * 2.4), anchor: UnitPoint(x: 0.5, y: 55.2 / 164.0))

            cuffs.fill(darkFill)
            cuffs.stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            Circle().fill(darkFill).overlay(Circle().stroke(pink, lineWidth: 1.35))
                .frame(width: 2.9, height: 2.9).position(x: 45.6, y: 63.4)
            Circle().fill(darkFill).overlay(Circle().stroke(pink, lineWidth: 1.35))
                .frame(width: 2.9, height: 2.9).position(x: 74.4, y: 63.4)
        }
    }
    private var pantsPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 43.2, y: 75.0))
            p.addQuadCurve(to: CGPoint(x: 76.8, y: 75.0), control: CGPoint(x: 60, y: 79.8))
            p.addCurve(to: CGPoint(x: 80.2, y: 98.8), control1: CGPoint(x: 81.6, y: 80.6), control2: CGPoint(x: 82.6, y: 88.0))
            p.addCurve(to: CGPoint(x: 74.8, y: 134.0), control1: CGPoint(x: 78.0, y: 108.8), control2: CGPoint(x: 76.0, y: 121.0))
            p.addLine(to: CGPoint(x: 64.4, y: 134.0)); p.addLine(to: CGPoint(x: 60, y: 95.0)); p.addLine(to: CGPoint(x: 55.6, y: 134.0))
            p.addLine(to: CGPoint(x: 45.2, y: 134.0))
            p.addCurve(to: CGPoint(x: 39.8, y: 98.8), control1: CGPoint(x: 44.0, y: 121.0), control2: CGPoint(x: 42.0, y: 108.8))
            p.addCurve(to: CGPoint(x: 43.2, y: 75.0), control1: CGPoint(x: 37.4, y: 88.0), control2: CGPoint(x: 38.4, y: 80.6))
            p.closeSubpath()
        }
    }

    private var pooledAnklePantsPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 44.5, y: 136.5))
            p.addQuadCurve(to: CGPoint(x: 75.5, y: 136.5), control: CGPoint(x: 60, y: 141.2))
            p.addCurve(to: CGPoint(x: 76.4, y: 152.8), control1: CGPoint(x: 78.2, y: 140.4), control2: CGPoint(x: 78.6, y: 146.5))
            p.addQuadCurve(to: CGPoint(x: 60.0, y: 153.2), control: CGPoint(x: 68.2, y: 155.6))
            p.addQuadCurve(to: CGPoint(x: 43.6, y: 152.8), control: CGPoint(x: 51.8, y: 155.6))
            p.addCurve(to: CGPoint(x: 44.5, y: 136.5), control1: CGPoint(x: 41.4, y: 146.5), control2: CGPoint(x: 41.8, y: 140.4))
            p.closeSubpath()
        }
        .scaleEffect(x: 1.0 - braJiggleY * 0.025, y: 1.0 + braJiggleY * 0.034, anchor: UnitPoint(x: 0.5, y: 50.0 / 164.0))
        .offset(x: -sway * 0.85, y: braJiggleY)
    }

    private func animatedPantsAndPool(phase ph: LockerHallwayPhase, sway: CGFloat) -> some View {
        ZStack {
            // Full fitted pants snapping cleanly downward during the yank
            ZStack {
                pantsPath.fill(darkFill.opacity(0.88))
                pantsPath.fill(pink.opacity(0.28))
                pantsPath.stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 43.5, y: 78.6))
                    p.addQuadCurve(to: CGPoint(x: 76.5, y: 78.6), control: CGPoint(x: 60, y: 83.2))
                }
                .stroke(Color.white.opacity(0.78), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                Circle().fill(Color.white).frame(width: 3.0, height: 3.0).position(x: 60, y: 80.7)
            }
            .frame(width: 120, height: 164)
            .scaleEffect(x: 1.0 - ph.yank * 0.14, y: 1.0 - ph.yank * 0.69, anchor: UnitPoint(x: 0.5, y: 134.0 / 164.0))
            .offset(y: ph.yank * 21.0)
            .opacity(Double(1.0 - ph.pooled))

            // Bunched pants pooled tightly around ankles rocking with her waddle
            ZStack {
                pooledAnklePantsPath.fill(darkFill.opacity(0.94))
                pooledAnklePantsPath.fill(pink.opacity(0.34))
                pooledAnklePantsPath.stroke(pink, style: StrokeStyle(lineWidth: 2.15, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 45.0, y: 139.2)); p.addQuadCurve(to: CGPoint(x: 75.0, y: 139.2), control: CGPoint(x: 60, y: 143.6))
                    p.move(to: CGPoint(x: 43.8, y: 144.2)); p.addQuadCurve(to: CGPoint(x: 60, y: 144.6), control: CGPoint(x: 52.0, y: 147.2))
                    p.addQuadCurve(to: CGPoint(x: 76.2, y: 144.2), control: CGPoint(x: 68.0, y: 147.2))
                    p.move(to: CGPoint(x: 44.2, y: 149.2)); p.addQuadCurve(to: CGPoint(x: 60, y: 149.4), control: CGPoint(x: 52.0, y: 151.8))
                    p.addQuadCurve(to: CGPoint(x: 75.8, y: 149.2), control: CGPoint(x: 68.0, y: 151.8))
                }
                .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                Circle().fill(Color.white).frame(width: 2.8, height: 2.8).position(x: 60, y: 141.4)
            }
            .frame(width: 120, height: 164)
            .offset(x: sway * 1.2, y: -abs(sway) * 1.0)
            .rotationEffect(.degrees(Double(sway) * 3.4), anchor: UnitPoint(x: 0.5, y: 146.0 / 164.0))
            .opacity(Double(ph.pooled))
        }
    }

    private func waistbandHands(phase ph: LockerHallwayPhase) -> some View {
        let leftHand = Path { p in
            p.move(to: CGPoint(x: 39.5, y: 73.2))
            p.addCurve(to: CGPoint(x: 49.4, y: 74.6), control1: CGPoint(x: 42.2, y: 71.2), control2: CGPoint(x: 47.4, y: 71.8))
            p.addLine(to: CGPoint(x: 49.6, y: 80.8))
            p.addCurve(to: CGPoint(x: 39.6, y: 80.2), control1: CGPoint(x: 47.2, y: 82.8), control2: CGPoint(x: 42.2, y: 82.8))
            p.closeSubpath()
        }
        let rightHand = Path { p in
            p.move(to: CGPoint(x: 80.5, y: 73.2))
            p.addCurve(to: CGPoint(x: 70.6, y: 74.6), control1: CGPoint(x: 77.8, y: 71.2), control2: CGPoint(x: 72.6, y: 71.8))
            p.addLine(to: CGPoint(x: 70.4, y: 80.8))
            p.addCurve(to: CGPoint(x: 80.4, y: 80.2), control1: CGPoint(x: 72.8, y: 82.8), control2: CGPoint(x: 77.8, y: 82.8))
            p.closeSubpath()
        }
        return ZStack {
            Group {
                leftHand.fill(darkFill)
                leftHand.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 43.2, y: 73.8)); p.addLine(to: CGPoint(x: 48.2, y: 75.2))
                    p.move(to: CGPoint(x: 43.0, y: 77.0)); p.addLine(to: CGPoint(x: 48.6, y: 77.6))
                    p.move(to: CGPoint(x: 43.4, y: 80.0)); p.addLine(to: CGPoint(x: 48.0, y: 79.8))
                }
                .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
            }
            .offset(x: ph.handOutX, y: ph.handY)

            Group {
                rightHand.fill(darkFill)
                rightHand.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 76.8, y: 73.8)); p.addLine(to: CGPoint(x: 71.8, y: 75.2))
                    p.move(to: CGPoint(x: 77.0, y: 77.0)); p.addLine(to: CGPoint(x: 71.4, y: 77.6))
                    p.move(to: CGPoint(x: 76.6, y: 80.0)); p.addLine(to: CGPoint(x: 72.0, y: 79.8))
                }
                .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
            }
            .offset(x: -ph.handOutX, y: ph.handY)
        }
        .opacity(ph.handOpacity)
    }
}

private struct AirplaneChallengeTiming {
    let bodyJoltY: CGFloat
    let bodyJoltScaleX: CGFloat
    let bodyJoltScaleY: CGFloat

    let pullProgress: CGFloat
    let dropPantsOffsetY: CGFloat
    let dropPantsScaleX: CGFloat
    let dropPantsScaleY: CGFloat
    let dropPantsOpacity: Double
    let scrunchOpacity: Double
    let yankStreaksOpacity: Double
    let yankStreaksOffsetY: CGFloat

    let handsOpacity: Double
    let handsOffsetX: CGFloat
    let handsOffsetY: CGFloat
    let downArrowOpacity: Double
    let downArrowOffsetY: CGFloat

    let blushOpacity: Double

    let hipShiftX: CGFloat
    let hipShiftY: CGFloat
    let hipAngle: Double

    let upperOffsetX: CGFloat
    let upperOffsetY: CGFloat
    let upperAngle: Double
    let upperScaleY: CGFloat
    let strainOpacity: Double

    let leftLegAngle: Double
    let leftLegOffsetX: CGFloat
    let leftLegOffsetY: CGFloat
    let leftLegScaleY: CGFloat
    let leftKickArcOpacity: Double
    let leftKickArcY: CGFloat

    let rightLegAngle: Double
    let rightLegOffsetX: CGFloat
    let rightLegOffsetY: CGFloat
    let rightLegScaleY: CGFloat
    let rightKickArcOpacity: Double
    let rightKickArcY: CGFloat

    let poolOpacity: Double
    let poolOffsetX: CGFloat
    let poolOffsetY: CGFloat
    let poolAngle: Double
    let poolScaleX: CGFloat
    let poolScaleY: CGFloat

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let t = min(1.0, max(0.0, (x - edge0) / max(0.0001, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    private static func lerpKeys(_ keys: [(Double, Double)], at p: Double) -> Double {
        guard let first = keys.first else { return 0 }
        if p <= first.0 { return first.1 }
        for i in 0..<(keys.count - 1) {
            let k0 = keys[i]
            let k1 = keys[i + 1]
            if p >= k0.0 && p <= k1.0 {
                let u = smoothstep(k0.0, k1.0, p)
                return k0.1 + (k1.1 - k0.1) * u
            }
        }
        return keys.last?.1 ?? 0
    }

    static func sample(elapsed rawElapsed: Double) -> AirplaneChallengeTiming {
        let t = max(0.0, rawElapsed)

        // Phase 1: Snappy whip-yank (anticipation 0..0.11s -> explosive rip 0.11..0.29s -> slam at ankles)
        let yankT = min(1.0, t / 0.72)
        let joltY = lerpKeys([(0.0, 0), (0.14, 0), (0.24, 3.6), (0.44, -2.4), (0.72, 0), (1.0, 0)], at: yankT)
        let joltSY = lerpKeys([(0.0, 1.0), (0.14, 1.0), (0.24, 0.96), (0.44, 1.02), (0.72, 1.0), (1.0, 1.0)], at: yankT)
        let joltSX = 1.0 + (1.0 - joltSY) * 0.75

        let dropT = min(1.0, t / 0.66)
        let dropY  = lerpKeys([(0.0, 0), (0.16, -2.4), (0.44, 27.0), (0.62, 28.0), (1.0, 28.0)], at: dropT)
        let dropSX = lerpKeys([(0.0, 1.0), (0.16, 0.98), (0.44, 1.10), (0.62, 1.12), (1.0, 1.12)], at: dropT)
        let dropSY = lerpKeys([(0.0, 1.0), (0.16, 1.03), (0.44, 0.36), (0.62, 0.32), (1.0, 0.32)], at: dropT)
        let dropOp = 1.0 - smoothstep(0.44, 0.62, dropT)
        let scrunchOp = smoothstep(0.16, 0.34, dropT) * (1.0 - smoothstep(0.48, 0.66, dropT)) * 0.88

        let streakT = min(1.0, t / 0.62)
        let streakOp = lerpKeys([(0.0, 0), (0.14, 0), (0.26, 0.95), (0.44, 0.55), (0.68, 0), (1.0, 0)], at: streakT)
        let streakY  = lerpKeys([(0.0, -6), (0.14, -6), (0.26, 4), (0.44, 14), (0.68, 18), (1.0, 18)], at: streakT)

        let handT = min(1.0, t / 0.78)
        let handX = lerpKeys([(0.0, 0), (0.14, 0.6), (0.38, -2.2), (0.58, -6.0), (1.0, -11.0)], at: handT)
        let handY = lerpKeys([(0.0, 0), (0.14, -2.8), (0.38, 63.0), (0.58, 61.0), (1.0, 59.0)], at: handT)
        let handOp = lerpKeys([(0.0, 0.95), (0.14, 1.0), (0.38, 1.0), (0.58, 0.50), (1.0, 0.0)], at: handT)

        let downOp = lerpKeys([(0.0, 0), (0.08, 0), (0.26, 1.0), (0.55, 0.45), (1.0, 0)], at: dropT)
        let downY  = lerpKeys([(0.0, -5), (0.08, -5), (0.26, 8), (0.55, 18), (1.0, 22)], at: dropT)

        let poolOp = smoothstep(0.34, 0.52, yankT)
        var poolX = 0.0
        var poolY = lerpKeys([(0.0, -6.0), (0.34, -6.0), (0.52, 1.4), (0.72, 0.0), (1.0, 0.0)], at: yankT)
        var poolAng = 0.0
        var poolSX = lerpKeys([(0.0, 0.90), (0.34, 0.90), (0.52, 1.12), (0.72, 1.0), (1.0, 1.0)], at: yankT)
        var poolSY = lerpKeys([(0.0, 1.16), (0.34, 1.16), (0.52, 0.84), (0.72, 1.0), (1.0, 1.0)], at: yankT)

        // Phase 2: Realistic articulated struggle loop (2.6s):
        // waist-pivot reach-down left -> left leg kick-up (pants hop & slam back) ->
        // waist-pivot reach-down right -> right leg kick-up (pants hop & slam back)
        var hipX = 0.0, hipY = 0.0, hipAng = 0.0
        var upX = 0.0, upY = 0.0, upAng = 0.0, upSY = 1.0, strain = 0.0
        var lAng = 0.0, lX = 0.0, lY = 0.0, lSY = 1.0, lArcOp = 0.0, lArcY = 3.0
        var rAng = 0.0, rX = 0.0, rY = 0.0, rSY = 1.0, rArcOp = 0.0, rArcY = 3.0
        var blushPulse = 0.84

        if t >= 0.72 {
            let p = (t - 0.72).truncatingRemainder(dividingBy: 2.60) / 2.60
            let ramp = smoothstep(0.72, 0.92, t)

            upAng  = lerpKeys([(0.00, 0), (0.12, -17.5), (0.18, -14.0), (0.24, -19.5), (0.36, 4.2), (0.48, 0), (0.58, 17.5), (0.64, 14.0), (0.70, 19.5), (0.82, -4.2), (0.94, 0), (1.00, 0)], at: p) * ramp
            upX    = lerpKeys([(0.00, 0), (0.12, -2.0), (0.18, -1.4), (0.24, -2.6), (0.36, 1.6), (0.48, 0), (0.58, 2.0), (0.64, 1.4), (0.70, 2.6), (0.82, -1.6), (0.94, 0), (1.00, 0)], at: p) * ramp
            upY    = lerpKeys([(0.00, 0), (0.12, 5.2), (0.18, 4.2), (0.24, 6.4), (0.36, 1.0), (0.48, 0.8), (0.58, 5.2), (0.64, 4.2), (0.70, 6.4), (0.82, 1.0), (0.94, 0.6), (1.00, 0)], at: p) * ramp
            upSY   = 1.0 - (1.0 - lerpKeys([(0.00, 1.0), (0.12, 0.96), (0.18, 0.97), (0.24, 0.945), (0.36, 0.99), (0.48, 0.99), (0.58, 0.96), (0.64, 0.97), (0.70, 0.945), (0.82, 0.99), (0.94, 0.995), (1.00, 1.0)], at: p)) * ramp
            strain = lerpKeys([(0.00, 0.14), (0.12, 0.88), (0.18, 0.52), (0.24, 1.0), (0.37, 0.42), (0.48, 0.14), (0.58, 0.88), (0.64, 0.52), (0.70, 1.0), (0.83, 0.42), (1.00, 0.14)], at: p) * ramp

            hipX   = lerpKeys([(0.00, 0), (0.24, -1.0), (0.36, 2.2), (0.48, 0), (0.70, 1.0), (0.82, -2.2), (0.94, 0), (1.00, 0)], at: p) * ramp
            hipY   = lerpKeys([(0.00, 0), (0.24, 1.4), (0.36, -1.2), (0.48, 0), (0.70, 1.4), (0.82, -1.2), (0.94, 0), (1.00, 0)], at: p) * ramp
            hipAng = lerpKeys([(0.00, 0), (0.24, -1.4), (0.36, 2.2), (0.48, 0), (0.70, 1.4), (0.82, -2.2), (0.94, 0), (1.00, 0)], at: p) * ramp

            lAng   = lerpKeys([(0.00, 0), (0.28, 0), (0.32, -2.5), (0.37, 16.5), (0.43, -1.2), (0.48, 0), (1.00, 0)], at: p) * ramp
            lX     = lerpKeys([(0.00, 0), (0.28, 0), (0.32, 0.6), (0.37, -1.2), (0.43, 0), (0.48, 0), (1.00, 0)], at: p) * ramp
            lY     = lerpKeys([(0.00, 0), (0.28, 0), (0.32, 1.2), (0.37, -5.8), (0.43, 0.8), (0.48, 0), (1.00, 0)], at: p) * ramp
            lSY    = 1.0 - (1.0 - lerpKeys([(0.00, 1.0), (0.28, 1.0), (0.32, 0.98), (0.37, 0.92), (0.43, 0.99), (0.48, 1.0), (1.00, 1.0)], at: p)) * ramp
            lArcOp = lerpKeys([(0.00, 0), (0.31, 0), (0.37, 0.95), (0.43, 0.35), (0.47, 0), (1.00, 0)], at: p) * ramp
            lArcY  = lerpKeys([(0.00, 3), (0.31, 3), (0.37, -4), (0.43, -7), (0.47, 3), (1.00, 3)], at: p)

            rAng   = lerpKeys([(0.00, 0), (0.74, 0), (0.78, 2.5), (0.83, -16.5), (0.89, 1.2), (0.94, 0), (1.00, 0)], at: p) * ramp
            rX     = lerpKeys([(0.00, 0), (0.74, 0), (0.78, -0.6), (0.83, 1.2), (0.89, 0), (0.94, 0), (1.00, 0)], at: p) * ramp
            rY     = lerpKeys([(0.00, 0), (0.74, 0), (0.78, 1.2), (0.83, -5.8), (0.89, 0.8), (0.94, 0), (1.00, 0)], at: p) * ramp
            rSY    = 1.0 - (1.0 - lerpKeys([(0.00, 1.0), (0.74, 1.0), (0.78, 0.98), (0.83, 0.92), (0.89, 0.99), (0.94, 1.0), (1.00, 1.0)], at: p)) * ramp
            rArcOp = lerpKeys([(0.00, 0), (0.77, 0), (0.83, 0.95), (0.89, 0.35), (0.93, 0), (1.00, 0)], at: p) * ramp
            rArcY  = lerpKeys([(0.00, 3), (0.77, 3), (0.83, -4), (0.89, -7), (0.93, 3), (1.00, 3)], at: p)

            poolX   = lerpKeys([(0.00, 0), (0.31, 0), (0.37, -1.8), (0.45, 0.4), (0.50, 0), (0.77, 0), (0.83, 1.8), (0.91, -0.4), (0.96, 0), (1.00, 0)], at: p) * ramp
            poolY   = lerpKeys([(0.00, 0), (0.24, -0.8), (0.31, 0), (0.37, -11.0), (0.45, 1.4), (0.50, 0), (0.70, -0.8), (0.77, 0), (0.83, -11.0), (0.91, 1.4), (0.96, 0), (1.00, 0)], at: p) * ramp
            poolAng = lerpKeys([(0.00, 0), (0.31, 0), (0.37, 10.0), (0.45, -1.5), (0.50, 0), (0.77, 0), (0.83, -10.0), (0.91, 1.5), (0.96, 0), (1.00, 0)], at: p) * ramp
            poolSX  = 1.0 + (lerpKeys([(0.00, 1.0), (0.24, 1.02), (0.31, 1.0), (0.37, 0.92), (0.45, 1.09), (0.50, 1.0), (0.70, 1.02), (0.77, 1.0), (0.83, 0.92), (0.91, 1.09), (0.96, 1.0), (1.00, 1.0)], at: p) - 1.0) * ramp
            poolSY  = 1.0 + (lerpKeys([(0.00, 1.0), (0.24, 0.98), (0.31, 1.0), (0.37, 1.15), (0.45, 0.87), (0.50, 1.0), (0.70, 0.98), (0.77, 1.0), (0.83, 1.15), (0.91, 0.87), (0.96, 1.0), (1.00, 1.0)], at: p) - 1.0) * ramp

            blushPulse = lerpKeys([(0.00, 0.84), (0.22, 1.0), (0.37, 1.0), (0.50, 0.86), (0.66, 1.0), (0.81, 1.0), (1.00, 0.84)], at: p)
        }

        let blush = smoothstep(0.26, 0.64, yankT) * blushPulse

        // WAIST_LOCK_CLAMP: keep upper torso pivoted cleanly at waist without disconnecting from hips
        upAng = upAng * (10.5 / 19.5)
        upX   = upX * (0.7 / 2.6)
        upY   = min(0.9, max(0.0, upY * (0.9 / 6.4)))
        upSY  = 1.0 - (1.0 - upSY) * 0.35
        lAng  = lAng * (12.0 / 16.5)
        lY    = max(-1.8, min(0.8, lY * (1.8 / 5.8)))
        rAng  = rAng * (12.0 / 16.5)
        rY    = max(-1.8, min(0.8, rY * (1.8 / 5.8)))
        return AirplaneChallengeTiming(
            bodyJoltY: CGFloat(joltY),
            bodyJoltScaleX: CGFloat(joltSX),
            bodyJoltScaleY: CGFloat(joltSY),
            pullProgress: CGFloat(smoothstep(0.16, 0.44, dropT)),
            dropPantsOffsetY: CGFloat(dropY),
            dropPantsScaleX: CGFloat(dropSX),
            dropPantsScaleY: CGFloat(dropSY),
            dropPantsOpacity: dropOp,
            scrunchOpacity: scrunchOp,
            yankStreaksOpacity: streakOp,
            yankStreaksOffsetY: CGFloat(streakY),
            handsOpacity: handOp,
            handsOffsetX: CGFloat(handX),
            handsOffsetY: CGFloat(handY),
            downArrowOpacity: downOp,
            downArrowOffsetY: CGFloat(downY),
            blushOpacity: blush,
            hipShiftX: CGFloat(hipX),
            hipShiftY: CGFloat(hipY),
            hipAngle: hipAng,
            upperOffsetX: CGFloat(upX),
            upperOffsetY: CGFloat(upY),
            upperAngle: upAng,
            upperScaleY: CGFloat(upSY),
            strainOpacity: strain,
            leftLegAngle: lAng,
            leftLegOffsetX: CGFloat(lX),
            leftLegOffsetY: CGFloat(lY),
            leftLegScaleY: CGFloat(lSY),
            leftKickArcOpacity: lArcOp,
            leftKickArcY: CGFloat(lArcY),
            rightLegAngle: rAng,
            rightLegOffsetX: CGFloat(rX),
            rightLegOffsetY: CGFloat(rY),
            rightLegScaleY: CGFloat(rSY),
            rightKickArcOpacity: rArcOp,
            rightKickArcY: CGFloat(rArcY),
            poolOpacity: poolOp,
            poolOffsetX: CGFloat(poolX),
            poolOffsetY: CGFloat(poolY),
            poolAngle: poolAng,
            poolScaleX: CGFloat(poolSX),
            poolScaleY: CGFloat(poolSY)
        )
    }
}

private struct AirplaneBlushView: View {
    let pink: Color
    let opacity: Double

    var body: some View {
        ZStack {
            Ellipse().fill(pink.opacity(0.62)).frame(width: 4.3, height: 2.4).position(x: 57.0, y: 25.5)
            Ellipse().fill(pink.opacity(0.62)).frame(width: 4.3, height: 2.4).position(x: 63.0, y: 25.5)
            Ellipse().fill(pink.opacity(0.28)).frame(width: 4.8, height: 1.4).position(x: 60.0, y: 25.7)
            Path { p in
                p.move(to: CGPoint(x: 55.8, y: 26.2)); p.addLine(to: CGPoint(x: 56.5, y: 24.8))
                p.move(to: CGPoint(x: 57.0, y: 26.2)); p.addLine(to: CGPoint(x: 57.7, y: 24.8))
                p.move(to: CGPoint(x: 62.3, y: 26.2)); p.addLine(to: CGPoint(x: 63.0, y: 24.8))
                p.move(to: CGPoint(x: 63.5, y: 26.2)); p.addLine(to: CGPoint(x: 64.2, y: 24.8))
            }.stroke(pink, style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
        }
        .frame(width: 120, height: 164)
        .opacity(opacity)
    }
}

private struct AirplaneTopOverlayView: View {
    let variant: PantsPullLoadingView.LoadingVariant
    let pink: Color

    private let darkFill = Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 21.0 / 255.0)

    var body: some View {
        Group {
            if variant == .airplaneCropTop {
                cropTopView
            } else if variant == .airplaneSweater {
                sweaterView
            } else if variant == .airplaneTShirt {
                tShirtView
            } else if variant == .airplaneBra {
                braView
            }
        }
    }

    private var cropTopView: some View {
        let shape = Path { p in
            p.move(to: CGPoint(x: 54.2, y: 33.4))
            p.addQuadCurve(to: CGPoint(x: 65.8, y: 33.4), control: CGPoint(x: 60, y: 39.2))
            p.addLine(to: CGPoint(x: 74.2, y: 34.6)); p.addLine(to: CGPoint(x: 82.8, y: 34.9))
            p.addLine(to: CGPoint(x: 82.8, y: 40.3)); p.addLine(to: CGPoint(x: 74.4, y: 40.9))
            p.addCurve(to: CGPoint(x: 73.8, y: 58.2), control1: CGPoint(x: 76.6, y: 47.0), control2: CGPoint(x: 77.6, y: 52.8))
            p.addQuadCurve(to: CGPoint(x: 46.2, y: 58.2), control: CGPoint(x: 60, y: 60.4))
            p.addCurve(to: CGPoint(x: 45.6, y: 40.9), control1: CGPoint(x: 42.4, y: 52.8), control2: CGPoint(x: 43.4, y: 47.0))
            p.addLine(to: CGPoint(x: 37.2, y: 40.3)); p.addLine(to: CGPoint(x: 37.2, y: 34.9))
            p.addLine(to: CGPoint(x: 45.8, y: 34.6)); p.closeSubpath()
        }
        return ZStack {
            shape.fill(darkFill.opacity(0.97))
            shape.fill(pink.opacity(0.24))
            shape.stroke(pink, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 54.5, y: 34.6)); p.addQuadCurve(to: CGPoint(x: 65.5, y: 34.6), control: CGPoint(x: 60, y: 40.3))
                p.move(to: CGPoint(x: 46.8, y: 56.6)); p.addQuadCurve(to: CGPoint(x: 73.2, y: 56.6), control: CGPoint(x: 60, y: 58.8))
                p.move(to: CGPoint(x: 38.5, y: 35.1)); p.addLine(to: CGPoint(x: 38.5, y: 40.1))
                p.move(to: CGPoint(x: 81.5, y: 35.1)); p.addLine(to: CGPoint(x: 81.5, y: 40.1))
            }
            .stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 46.5, y: 52.8)); p.addQuadCurve(to: CGPoint(x: 58.8, y: 53.0), control: CGPoint(x: 53, y: 56.4))
                p.move(to: CGPoint(x: 73.5, y: 52.8)); p.addQuadCurve(to: CGPoint(x: 61.2, y: 53.0), control: CGPoint(x: 67, y: 56.4))
            }
            .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        }
    }

    private var sweaterView: some View {
        let shape = Path { p in
            p.move(to: CGPoint(x: 54.6, y: 31.8))
            p.addQuadCurve(to: CGPoint(x: 65.4, y: 31.8), control: CGPoint(x: 60, y: 35.6))
            p.addLine(to: CGPoint(x: 74.5, y: 34.0)); p.addLine(to: CGPoint(x: 95.8, y: 34.6))
            p.addLine(to: CGPoint(x: 95.8, y: 40.6)); p.addLine(to: CGPoint(x: 75.2, y: 41.8))
            p.addCurve(to: CGPoint(x: 72.4, y: 72.4), control1: CGPoint(x: 76.6, y: 50.2), control2: CGPoint(x: 74.2, y: 61.0))
            p.addQuadCurve(to: CGPoint(x: 47.6, y: 72.4), control: CGPoint(x: 60, y: 74.6))
            p.addCurve(to: CGPoint(x: 44.8, y: 41.8), control1: CGPoint(x: 45.8, y: 61.0), control2: CGPoint(x: 43.4, y: 50.2))
            p.addLine(to: CGPoint(x: 24.2, y: 40.6)); p.addLine(to: CGPoint(x: 24.2, y: 34.6))
            p.addLine(to: CGPoint(x: 45.5, y: 34.0)); p.closeSubpath()
        }
        return ZStack {
            shape.fill(darkFill.opacity(0.97))
            shape.fill(pink.opacity(0.28))
            shape.stroke(pink, style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 53.8, y: 33.4)); p.addQuadCurve(to: CGPoint(x: 66.2, y: 33.4), control: CGPoint(x: 60, y: 37.8))
                p.move(to: CGPoint(x: 48.1, y: 69.2)); p.addQuadCurve(to: CGPoint(x: 71.9, y: 69.2), control: CGPoint(x: 60, y: 71.2))
                p.move(to: CGPoint(x: 27.8, y: 34.9)); p.addLine(to: CGPoint(x: 27.8, y: 40.3))
                p.move(to: CGPoint(x: 92.2, y: 34.9)); p.addLine(to: CGPoint(x: 92.2, y: 40.3))
            }
            .stroke(Color.white.opacity(0.66), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            Path { p in
                for (x, y1, y2) in [(51.0, 69.8, 72.6), (55.5, 70.4, 73.1), (60.0, 70.6, 73.3), (64.5, 70.4, 73.1), (69.0, 69.8, 72.6)] {
                    p.move(to: CGPoint(x: x, y: y1)); p.addLine(to: CGPoint(x: x, y: y2))
                }
            }
            .stroke(Color.white.opacity(0.42), style: StrokeStyle(lineWidth: 1.0, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 46.8, y: 53.5)); p.addQuadCurve(to: CGPoint(x: 59.0, y: 54.0), control: CGPoint(x: 53.5, y: 57.5))
                p.move(to: CGPoint(x: 73.2, y: 53.5)); p.addQuadCurve(to: CGPoint(x: 61.0, y: 54.0), control: CGPoint(x: 66.5, y: 57.5))
                p.move(to: CGPoint(x: 49.0, y: 62.5)); p.addQuadCurve(to: CGPoint(x: 58.2, y: 62.2), control: CGPoint(x: 54.5, y: 64.2))
                p.move(to: CGPoint(x: 71.0, y: 62.5)); p.addQuadCurve(to: CGPoint(x: 61.8, y: 62.2), control: CGPoint(x: 65.5, y: 64.2))
            }
            .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        }
    }

    private var tShirtView: some View {
        let shape = Path { p in
            p.move(to: CGPoint(x: 54.8, y: 32.6))
            p.addQuadCurve(to: CGPoint(x: 65.2, y: 32.6), control: CGPoint(x: 60, y: 37.4))
            p.addLine(to: CGPoint(x: 74.2, y: 34.4)); p.addLine(to: CGPoint(x: 87.0, y: 34.8))
            p.addLine(to: CGPoint(x: 87.0, y: 40.4)); p.addLine(to: CGPoint(x: 74.6, y: 41.2))
            p.addCurve(to: CGPoint(x: 71.8, y: 72.2), control1: CGPoint(x: 75.4, y: 49.8), control2: CGPoint(x: 73.0, y: 60.4))
            p.addQuadCurve(to: CGPoint(x: 48.2, y: 72.2), control: CGPoint(x: 60, y: 74.2))
            p.addCurve(to: CGPoint(x: 45.4, y: 41.2), control1: CGPoint(x: 47.0, y: 60.4), control2: CGPoint(x: 44.6, y: 49.8))
            p.addLine(to: CGPoint(x: 33.0, y: 40.4)); p.addLine(to: CGPoint(x: 33.0, y: 34.8))
            p.addLine(to: CGPoint(x: 45.8, y: 34.4)); p.closeSubpath()
        }
        return ZStack {
            shape.fill(darkFill.opacity(0.97))
            shape.fill(pink.opacity(0.22))
            shape.stroke(pink, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 54.6, y: 34.0)); p.addQuadCurve(to: CGPoint(x: 65.4, y: 34.0), control: CGPoint(x: 60, y: 38.8))
                p.move(to: CGPoint(x: 34.6, y: 35.0)); p.addLine(to: CGPoint(x: 34.6, y: 40.2))
                p.move(to: CGPoint(x: 85.4, y: 35.0)); p.addLine(to: CGPoint(x: 85.4, y: 40.2))
                p.move(to: CGPoint(x: 48.5, y: 70.4)); p.addQuadCurve(to: CGPoint(x: 71.5, y: 70.4), control: CGPoint(x: 60, y: 72.3))
            }
            .stroke(Color.white.opacity(0.64), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 46.8, y: 53.6)); p.addQuadCurve(to: CGPoint(x: 59.0, y: 53.8), control: CGPoint(x: 53.5, y: 57.2))
                p.move(to: CGPoint(x: 73.2, y: 53.6)); p.addQuadCurve(to: CGPoint(x: 61.0, y: 53.8), control: CGPoint(x: 66.5, y: 57.2))
            }
            .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
        }
    }

    private var braView: some View {
        let cups = Path { p in
            p.move(to: CGPoint(x: 45.0, y: 44.2))
            p.addQuadCurve(to: CGPoint(x: 58.7, y: 51.8), control: CGPoint(x: 52.0, y: 42.4))
            p.addCurve(to: CGPoint(x: 42.8, y: 50.8), control1: CGPoint(x: 54.2, y: 60.8), control2: CGPoint(x: 42.0, y: 60.4))
            p.addCurve(to: CGPoint(x: 45.0, y: 44.2), control1: CGPoint(x: 43.1, y: 47.6), control2: CGPoint(x: 43.9, y: 45.6))
            p.closeSubpath()

            p.move(to: CGPoint(x: 75.0, y: 44.2))
            p.addQuadCurve(to: CGPoint(x: 61.3, y: 51.8), control: CGPoint(x: 68.0, y: 42.4))
            p.addCurve(to: CGPoint(x: 77.2, y: 50.8), control1: CGPoint(x: 65.8, y: 60.8), control2: CGPoint(x: 78.0, y: 60.4))
            p.addCurve(to: CGPoint(x: 75.0, y: 44.2), control1: CGPoint(x: 76.9, y: 47.6), control2: CGPoint(x: 76.1, y: 45.6))
            p.closeSubpath()
        }
        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 50.0, y: 34.4)); p.addCurve(to: CGPoint(x: 48.4, y: 44.2), control1: CGPoint(x: 49.4, y: 37.8), control2: CGPoint(x: 48.8, y: 41.0))
                p.move(to: CGPoint(x: 70.0, y: 34.4)); p.addCurve(to: CGPoint(x: 71.6, y: 44.2), control1: CGPoint(x: 70.6, y: 37.8), control2: CGPoint(x: 71.2, y: 41.0))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
            cups.fill(darkFill.opacity(0.97))
            cups.fill(pink.opacity(0.32))
            cups.stroke(pink, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 58.4, y: 52.6)); p.addQuadCurve(to: CGPoint(x: 61.6, y: 52.6), control: CGPoint(x: 60, y: 54.0))
                p.move(to: CGPoint(x: 44.8, y: 57.6)); p.addQuadCurve(to: CGPoint(x: 75.2, y: 57.6), control: CGPoint(x: 60, y: 60.2))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.95, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 45.8, y: 46.2)); p.addQuadCurve(to: CGPoint(x: 57.6, y: 51.8), control: CGPoint(x: 52.0, y: 44.8))
                p.move(to: CGPoint(x: 74.2, y: 46.2)); p.addQuadCurve(to: CGPoint(x: 62.4, y: 51.8), control: CGPoint(x: 68.0, y: 44.8))
            }
            .stroke(Color.white.opacity(0.58), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
            Circle().fill(Color.white).frame(width: 2.7, height: 2.7).position(x: 60, y: 54.2)
        }
    }
}

private struct AirplaneDroppingPantsView: View {
    let pink: Color
    let offsetY: CGFloat
    let scaleX: CGFloat
    let scaleY: CGFloat
    let scrunchOpacity: Double
    let opacity: Double

    private let darkFill = Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0)

    private var fullPantsPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 43.2, y: 74.5))
            p.addQuadCurve(to: CGPoint(x: 76.8, y: 74.5), control: CGPoint(x: 60, y: 79.4))
            p.addCurve(to: CGPoint(x: 80.2, y: 98.5), control1: CGPoint(x: 81.6, y: 80.2), control2: CGPoint(x: 82.6, y: 87.5))
            p.addCurve(to: CGPoint(x: 74.8, y: 132), control1: CGPoint(x: 78.0, y: 108.5), control2: CGPoint(x: 76.0, y: 120))
            p.addLine(to: CGPoint(x: 64.4, y: 132))
            p.addLine(to: CGPoint(x: 60, y: 94.5))
            p.addLine(to: CGPoint(x: 55.6, y: 132))
            p.addLine(to: CGPoint(x: 45.2, y: 132))
            p.addCurve(to: CGPoint(x: 39.8, y: 98.5), control1: CGPoint(x: 44.0, y: 120), control2: CGPoint(x: 42.0, y: 108.5))
            p.addCurve(to: CGPoint(x: 43.2, y: 74.5), control1: CGPoint(x: 37.4, y: 87.5), control2: CGPoint(x: 38.4, y: 80.2))
            p.closeSubpath()
        }
    }

    var body: some View {
        ZStack {
            fullPantsPath.fill(darkFill.opacity(0.88))
            fullPantsPath.fill(pink.opacity(0.24))
            fullPantsPath.stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))

            Path { p in
                p.move(to: CGPoint(x: 43.5, y: 78.2))
                p.addQuadCurve(to: CGPoint(x: 76.5, y: 78.2), control: CGPoint(x: 60, y: 82.8))
            }
            .stroke(Color.white.opacity(0.76), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 42.8, y: 81.8)); p.addCurve(to: CGPoint(x: 45.2, y: 91), control1: CGPoint(x: 47.2, y: 83.8), control2: CGPoint(x: 48.2, y: 88))
                p.move(to: CGPoint(x: 77.2, y: 81.8)); p.addCurve(to: CGPoint(x: 74.8, y: 91), control1: CGPoint(x: 72.8, y: 83.8), control2: CGPoint(x: 71.8, y: 88))
                p.move(to: CGPoint(x: 52, y: 76.3)); p.addLine(to: CGPoint(x: 52, y: 80.3))
                p.move(to: CGPoint(x: 68, y: 76.3)); p.addLine(to: CGPoint(x: 68, y: 80.3))
            }
            .stroke(Color.white.opacity(0.44), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

            Circle().fill(Color.white).frame(width: 3.0, height: 3.0).position(x: 60, y: 80.3)

            Path { p in
                p.move(to: CGPoint(x: 40.5, y: 89))
                p.addQuadCurve(to: CGPoint(x: 60, y: 89), control: CGPoint(x: 50, y: 92.4))
                p.addQuadCurve(to: CGPoint(x: 79.5, y: 89), control: CGPoint(x: 70, y: 92.4))
                p.move(to: CGPoint(x: 43.5, y: 110)); p.addQuadCurve(to: CGPoint(x: 57.5, y: 110), control: CGPoint(x: 50.5, y: 113))
                p.move(to: CGPoint(x: 62.5, y: 110)); p.addQuadCurve(to: CGPoint(x: 76.5, y: 110), control: CGPoint(x: 69.5, y: 113))
            }
            .stroke(Color.white.opacity(scrunchOpacity), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
        }
        .frame(width: 120, height: 164)
        .scaleEffect(x: scaleX, y: scaleY, anchor: UnitPoint(x: 0.5, y: 132.0 / 164.0))
        .offset(y: offsetY)
        .opacity(opacity)
    }
}

private struct AirplanePooledAnklePantsView: View {
    let pink: Color
    let offsetX: CGFloat
    let offsetY: CGFloat
    let angle: Double
    let scaleX: CGFloat
    let scaleY: CGFloat
    let opacity: Double

    private let darkFill = Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0)

    private var pooledPath: Path {
        Path { p in
            p.move(to: CGPoint(x: 44.5, y: 135.5))
            p.addQuadCurve(to: CGPoint(x: 75.5, y: 135.5), control: CGPoint(x: 60, y: 140.4))
            p.addCurve(to: CGPoint(x: 78.6, y: 151.2), control1: CGPoint(x: 79.8, y: 139.5), control2: CGPoint(x: 81.2, y: 145.6))
            p.addCurve(to: CGPoint(x: 72.4, y: 158.4), control1: CGPoint(x: 80.2, y: 154.6), control2: CGPoint(x: 78.0, y: 158.2))
            p.addLine(to: CGPoint(x: 63.2, y: 157.8))
            p.addQuadCurve(to: CGPoint(x: 56.8, y: 157.8), control: CGPoint(x: 60, y: 155.2))
            p.addLine(to: CGPoint(x: 47.6, y: 158.4))
            p.addCurve(to: CGPoint(x: 41.4, y: 151.2), control1: CGPoint(x: 42.0, y: 158.2), control2: CGPoint(x: 39.8, y: 154.6))
            p.addCurve(to: CGPoint(x: 44.5, y: 135.5), control1: CGPoint(x: 38.8, y: 145.6), control2: CGPoint(x: 40.2, y: 139.5))
            p.closeSubpath()
        }
    }

    var body: some View {
        ZStack {
            Ellipse().fill(Color.black.opacity(0.42)).frame(width: 46, height: 4.4).position(x: 60, y: 159.0)
            pooledPath.fill(darkFill.opacity(0.90))
            pooledPath.fill(pink.opacity(0.28))
            pooledPath.stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))

            Path { p in
                p.move(to: CGPoint(x: 44.8, y: 138.6))
                p.addQuadCurve(to: CGPoint(x: 75.2, y: 138.6), control: CGPoint(x: 60, y: 143.4))
            }
            .stroke(Color.white.opacity(0.78), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 52.5, y: 137.4)); p.addLine(to: CGPoint(x: 52.5, y: 140.8))
                p.move(to: CGPoint(x: 67.5, y: 137.4)); p.addLine(to: CGPoint(x: 67.5, y: 140.8))
                p.move(to: CGPoint(x: 60.0, y: 142.8)); p.addLine(to: CGPoint(x: 60.0, y: 147.2))
            }
            .stroke(Color.white.opacity(0.48), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

            Circle().fill(Color.white).frame(width: 2.9, height: 2.9).position(x: 60, y: 141.0)

            Path { p in
                p.move(to: CGPoint(x: 42.2, y: 145.2))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: 145.8), control: CGPoint(x: 51, y: 148.5))
                p.addQuadCurve(to: CGPoint(x: 77.8, y: 145.2), control: CGPoint(x: 69, y: 148.5))
                p.move(to: CGPoint(x: 41.0, y: 151.0))
                p.addQuadCurve(to: CGPoint(x: 59.5, y: 151.4), control: CGPoint(x: 50, y: 154.2))
                p.addQuadCurve(to: CGPoint(x: 79.0, y: 151.0), control: CGPoint(x: 69, y: 154.2))
                p.move(to: CGPoint(x: 44.0, y: 155.8)); p.addQuadCurve(to: CGPoint(x: 57.5, y: 155.4), control: CGPoint(x: 51.5, y: 157.8))
                p.move(to: CGPoint(x: 62.5, y: 155.4)); p.addQuadCurve(to: CGPoint(x: 76.0, y: 155.8), control: CGPoint(x: 68.5, y: 157.8))
            }
            .stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        }
        .frame(width: 120, height: 164)
        .scaleEffect(x: scaleX, y: scaleY, anchor: UnitPoint(x: 0.5, y: 156.0 / 164.0))
        .rotationEffect(.degrees(angle), anchor: UnitPoint(x: 0.5, y: 156.0 / 164.0))
        .offset(x: offsetX, y: offsetY)
        .opacity(opacity)
    }
}

private struct AirplaneChallengeSceneView: View {
    let variant: PantsPullLoadingView.LoadingVariant
    let pink: Color
    @State private var startedAt = Date()

    var body: some View {
        VFThrottledAnimationTimeline(fps: 30.0) { date in
            let elapsed = max(0, date.timeIntervalSince(startedAt))
            let pose = AirplaneChallengeTiming.sample(elapsed: elapsed)
            ZStack {
                stageBackdrop(elapsed)

                ZStack {
                    yankCues(pose)
                    broomAndTorsoGroup(pose)
                    pantsAndHandsGroup(pose)
                    MinimalHandsPair(
                        leftX: 32.5,
                        rightX: 87.5,
                        y: 75,
                        leftOffset: CGSize(width: pose.handsOffsetX, height: pose.handsOffsetY),
                        rightOffset: CGSize(width: -pose.handsOffsetX, height: pose.handsOffsetY)
                    )
                    .opacity(pose.handsOpacity)
                }
                .frame(width: 120, height: 164)
                .scaleEffect(0.92, anchor: UnitPoint(x: 0.5, y: 10.0 / 164.0))
                .position(x: 160, y: 152)

                stageAudienceForeground(elapsed)
            }
            .frame(width: 320, height: 320)
            .clipped()
        }
        .onAppear { startedAt = Date() }
        .onChange(of: variant) { _ in startedAt = Date() }
    }

    private func stageBackdrop(_ elapsed: Double) -> some View {
        let spotReveal = min(1.0, max(0.0, (elapsed - 0.36) / 0.22))
        let spotPulse = 0.85 + 0.15 * (0.5 + 0.5 * sin(max(0.0, elapsed - 0.58) * 2.4))
        let spotOp = spotReveal * spotPulse
        return ZStack {
            LinearGradient(
                colors: [
                    Color(red: 12.0 / 255.0, green: 10.0 / 255.0, blue: 16.0 / 255.0),
                    Color(red: 18.0 / 255.0, green: 13.0 / 255.0, blue: 21.0 / 255.0),
                    Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 15.0 / 255.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            Path { p in
                for ry in [18.0, 42.0, 58.0] {
                    p.move(to: CGPoint(x: 0, y: ry)); p.addLine(to: CGPoint(x: 320, y: ry))
                }
                for rx in [48.0, 96.0, 144.0, 176.0, 224.0, 272.0] {
                    p.move(to: CGPoint(x: rx, y: 0)); p.addLine(to: CGPoint(x: rx, y: 74))
                }
            }
            .stroke(Color.white.opacity(0.11), lineWidth: 1.0)

            Group {
                Path { p in
                    p.move(to: CGPoint(x: 68, y: 76)); p.addLine(to: CGPoint(x: 92, y: 76))
                    p.addLine(to: CGPoint(x: 202, y: 222)); p.addLine(to: CGPoint(x: 114, y: 222)); p.closeSubpath()
                }
                .fill(pink.opacity(0.13 * spotOp))
                Path { p in
                    p.move(to: CGPoint(x: 228, y: 76)); p.addLine(to: CGPoint(x: 252, y: 76))
                    p.addLine(to: CGPoint(x: 206, y: 222)); p.addLine(to: CGPoint(x: 118, y: 222)); p.closeSubpath()
                }
                .fill(pink.opacity(0.13 * spotOp))
                Ellipse()
                    .fill(pink.opacity(0.16 * spotOp))
                    .overlay(Ellipse().stroke(Color.white.opacity(0.22 * spotOp), lineWidth: 0.9))
                    .frame(width: 84, height: 15).position(x: 160, y: 212)
            }

            Path { p in
                p.move(to: CGPoint(x: 0, y: 0)); p.addLine(to: CGPoint(x: 320, y: 0)); p.addLine(to: CGPoint(x: 320, y: 30))
                p.addQuadCurve(to: CGPoint(x: 240, y: 28), control: CGPoint(x: 280, y: 44))
                p.addQuadCurve(to: CGPoint(x: 160, y: 26), control: CGPoint(x: 200, y: 42))
                p.addQuadCurve(to: CGPoint(x: 80, y: 28), control: CGPoint(x: 120, y: 42))
                p.addQuadCurve(to: CGPoint(x: 0, y: 30), control: CGPoint(x: 40, y: 44))
                p.closeSubpath()
            }
            .fill(Color(red: 21.0 / 255.0, green: 14.0 / 255.0, blue: 24.0 / 255.0).opacity(0.95))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 30))
                    p.addQuadCurve(to: CGPoint(x: 80, y: 28), control: CGPoint(x: 40, y: 44))
                    p.addQuadCurve(to: CGPoint(x: 160, y: 26), control: CGPoint(x: 120, y: 42))
                    p.addQuadCurve(to: CGPoint(x: 240, y: 28), control: CGPoint(x: 200, y: 42))
                    p.addQuadCurve(to: CGPoint(x: 320, y: 30), control: CGPoint(x: 280, y: 44))
                }.stroke(pink.opacity(0.52), lineWidth: 1.4)
            )

            Path { p in
                p.move(to: CGPoint(x: 0, y: 26)); p.addLine(to: CGPoint(x: 102, y: 26))
                p.addCurve(to: CGPoint(x: 86, y: 136), control1: CGPoint(x: 94, y: 66), control2: CGPoint(x: 92, y: 104))
                p.addCurve(to: CGPoint(x: 96, y: 221), control1: CGPoint(x: 90, y: 168), control2: CGPoint(x: 94, y: 196))
                p.addLine(to: CGPoint(x: 0, y: 221)); p.closeSubpath()

                p.move(to: CGPoint(x: 320, y: 26)); p.addLine(to: CGPoint(x: 218, y: 26))
                p.addCurve(to: CGPoint(x: 234, y: 136), control1: CGPoint(x: 226, y: 66), control2: CGPoint(x: 228, y: 104))
                p.addCurve(to: CGPoint(x: 224, y: 221), control1: CGPoint(x: 230, y: 168), control2: CGPoint(x: 226, y: 196))
                p.addLine(to: CGPoint(x: 320, y: 221)); p.closeSubpath()
            }
            .fill(Color(red: 17.0 / 255.0, green: 13.0 / 255.0, blue: 21.0 / 255.0).opacity(0.76))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 102, y: 26))
                    p.addCurve(to: CGPoint(x: 86, y: 136), control1: CGPoint(x: 94, y: 66), control2: CGPoint(x: 92, y: 104))
                    p.addCurve(to: CGPoint(x: 96, y: 221), control1: CGPoint(x: 90, y: 168), control2: CGPoint(x: 94, y: 196))
                    p.move(to: CGPoint(x: 218, y: 26))
                    p.addCurve(to: CGPoint(x: 234, y: 136), control1: CGPoint(x: 226, y: 66), control2: CGPoint(x: 228, y: 104))
                    p.addCurve(to: CGPoint(x: 224, y: 221), control1: CGPoint(x: 230, y: 168), control2: CGPoint(x: 226, y: 196))
                }.stroke(pink.opacity(0.36), lineWidth: 1.2)
            )

            Path { p in
                p.move(to: CGPoint(x: 0, y: 26)); p.addLine(to: CGPoint(x: 46, y: 26))
                p.addCurve(to: CGPoint(x: 24, y: 146), control1: CGPoint(x: 36, y: 74), control2: CGPoint(x: 32, y: 112))
                p.addCurve(to: CGPoint(x: 38, y: 221), control1: CGPoint(x: 30, y: 178), control2: CGPoint(x: 35, y: 202))
                p.addLine(to: CGPoint(x: 0, y: 221)); p.closeSubpath()

                p.move(to: CGPoint(x: 320, y: 26)); p.addLine(to: CGPoint(x: 274, y: 26))
                p.addCurve(to: CGPoint(x: 296, y: 146), control1: CGPoint(x: 284, y: 74), control2: CGPoint(x: 288, y: 112))
                p.addCurve(to: CGPoint(x: 282, y: 221), control1: CGPoint(x: 290, y: 178), control2: CGPoint(x: 285, y: 202))
                p.addLine(to: CGPoint(x: 320, y: 221)); p.closeSubpath()
            }
            .fill(Color(red: 21.0 / 255.0, green: 14.0 / 255.0, blue: 24.0 / 255.0).opacity(0.94))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 46, y: 26))
                    p.addCurve(to: CGPoint(x: 24, y: 146), control1: CGPoint(x: 36, y: 74), control2: CGPoint(x: 32, y: 112))
                    p.addCurve(to: CGPoint(x: 38, y: 221), control1: CGPoint(x: 30, y: 178), control2: CGPoint(x: 35, y: 202))
                    p.move(to: CGPoint(x: 274, y: 26))
                    p.addCurve(to: CGPoint(x: 296, y: 146), control1: CGPoint(x: 284, y: 74), control2: CGPoint(x: 288, y: 112))
                    p.addCurve(to: CGPoint(x: 282, y: 221), control1: CGPoint(x: 290, y: 178), control2: CGPoint(x: 285, y: 202))
                }.stroke(pink.opacity(0.55), lineWidth: 1.45)
            )
            Path { p in
                p.move(to: CGPoint(x: 0, y: 146)); p.addLine(to: CGPoint(x: 24, y: 146))
                p.move(to: CGPoint(x: 296, y: 146)); p.addLine(to: CGPoint(x: 320, y: 146))
            }
            .stroke(pink.opacity(0.88), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 8, y: 72)); p.addLine(to: CGPoint(x: 312, y: 72))
                p.move(to: CGPoint(x: 8, y: 76)); p.addLine(to: CGPoint(x: 312, y: 76))
            }
            .stroke(Color.white.opacity(0.36), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            ForEach([CGFloat(68.0), CGFloat(116.0), CGFloat(160.0), CGFloat(204.0), CGFloat(252.0)], id: \.self) { lx in
                Capsule().fill(pink.opacity(0.90)).frame(width: 9.0, height: 4.0).position(x: lx, y: 76.5)
            }

            Path { p in
                p.move(to: CGPoint(x: 32, y: 200)); p.addLine(to: CGPoint(x: 288, y: 200))
                p.addLine(to: CGPoint(x: 320, y: 222)); p.addLine(to: CGPoint(x: 0, y: 222)); p.closeSubpath()
            }
            .fill(Color(red: 19.0 / 255.0, green: 16.0 / 255.0, blue: 23.0 / 255.0).opacity(0.96))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 32, y: 200)); p.addLine(to: CGPoint(x: 288, y: 200))
                    for (xTop, xBot) in [(72.0, 44.0), (116.0, 102.0), (160.0, 160.0), (204.0, 218.0), (248.0, 276.0)] {
                        p.move(to: CGPoint(x: xTop, y: 200)); p.addLine(to: CGPoint(x: xBot, y: 222))
                    }
                }.stroke(Color.white.opacity(0.24), lineWidth: 1.05)
            )
            Rectangle()
                .fill(Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 14.0 / 255.0))
                .frame(width: 320, height: 98)
                .position(x: 160, y: 271)
            Path { p in p.move(to: CGPoint(x: 0, y: 222)); p.addLine(to: CGPoint(x: 320, y: 222)) }
                .stroke(pink.opacity(0.90), lineWidth: 2.1)
            ForEach([CGFloat(44.0), CGFloat(104.0), CGFloat(160.0), CGFloat(216.0), CGFloat(276.0)], id: \.self) { fx in
                Ellipse().fill(pink.opacity(0.80)).frame(width: 6.4, height: 2.8).position(x: fx, y: 221.2)
            }
        }
    }

    private func stageAudienceForeground(_ elapsed: Double) -> some View {
        let laughEnv = min(1.0, max(0.0, (elapsed - 0.42) / 0.16))
        let bobA = CGFloat(-abs(sin(elapsed * 14.2))) * 4.0 * CGFloat(laughEnv)
        let tiltA = sin(elapsed * 14.2) * 3.4 * laughEnv
        let bobB = CGFloat(-abs(sin(elapsed * 13.2 + 1.1))) * 4.2 * CGFloat(laughEnv)
        let tiltB = -sin(elapsed * 13.2 + 1.1) * 3.4 * laughEnv
        let bobC = CGFloat(-abs(sin(elapsed * 15.0 + 0.5))) * 3.6 * CGFloat(laughEnv)
        let recOn = sin(elapsed * 7.0) > 0

        let lp1 = ((elapsed + 0.1).truncatingRemainder(dividingBy: 1.3)) / 1.3
        let lp2 = ((elapsed + 0.7).truncatingRemainder(dividingBy: 1.3)) / 1.3
        let lp3 = ((elapsed + 0.4).truncatingRemainder(dividingBy: 1.45)) / 1.45

        let f1p = (elapsed.truncatingRemainder(dividingBy: 1.5)) / 1.5
        let f2p = ((elapsed + 0.55).truncatingRemainder(dividingBy: 1.7)) / 1.7
        let f3p = ((elapsed + 1.05).truncatingRemainder(dividingBy: 1.9)) / 1.9
        let f4p = ((elapsed + 0.32).truncatingRemainder(dividingBy: 1.6)) / 1.6
        let f1 = (f1p > 0.12 && f1p < 0.34) ? laughEnv * sin(((f1p - 0.12) / 0.22) * .pi) : 0.0
        let f2 = (f2p > 0.12 && f2p < 0.34) ? laughEnv * sin(((f2p - 0.12) / 0.22) * .pi) : 0.0
        let f3 = (f3p > 0.12 && f3p < 0.34) ? laughEnv * sin(((f3p - 0.12) / 0.22) * .pi) : 0.0
        let f4 = (f4p > 0.12 && f4p < 0.34) ? laughEnv * sin(((f4p - 0.12) / 0.22) * .pi) : 0.0

        let row1L: [(CGFloat, CGFloat, CGFloat, Int)] = [
            (12, 232, 0.72, 0), (32, 234, 0.74, 1), (52, 231, 0.72, 6), (72, 235, 0.74, 5),
            (91, 233, 0.76, 3), (109, 235, 0.76, 1), (128, 233, 0.75, 0), (146, 235, 0.75, 6)
        ]
        let row1R: [(CGFloat, CGFloat, CGFloat, Int)] = [
            (162, 234, 0.76, 5), (179, 235, 0.75, 4), (197, 233, 0.75, 0), (215, 235, 0.76, 2),
            (234, 233, 0.74, 6), (254, 235, 0.74, 0), (274, 231, 0.72, 5), (294, 234, 0.74, 2), (312, 232, 0.72, 0)
        ]
        let row2: [(CGFloat, CGFloat, CGFloat, Int)] = [
            (18, 255, 0.92, 5), (46, 257, 0.94, 3), (74, 254, 0.95, 0), (99, 257, 0.96, 1),
            (123, 255, 0.96, 6), (147, 258, 0.96, 0), (173, 257, 0.96, 5), (198, 255, 0.96, 4),
            (223, 257, 0.96, 2), (249, 254, 0.95, 6), (277, 257, 0.94, 0), (305, 255, 0.92, 5)
        ]
        let row3L: [(CGFloat, CGFloat, CGFloat, Int)] = [
            (24, 287, 1.24, 0), (63, 290, 1.28, 1), (101, 287, 1.32, 5), (139, 291, 1.28, 3)
        ]
        let row3R: [(CGFloat, CGFloat, CGFloat, Int)] = [
            (181, 291, 1.28, 6), (219, 287, 1.32, 2), (258, 290, 1.28, 5), (296, 287, 1.24, 0)
        ]

        func crowdRow(_ specs: [(CGFloat, CGFloat, CGFloat, Int)], baseY: CGFloat, fill: Color, strokeOp: Double, sw: CGFloat) -> some View {
            let bodies = Path { p in
                for (cx, hy, s, _) in specs {
                    p.move(to: CGPoint(x: cx - 15.0 * s, y: baseY))
                    p.addCurve(to: CGPoint(x: cx - 3.5 * s, y: hy + 8.4 * s), control1: CGPoint(x: cx - 13.8 * s, y: hy + 11.2 * s), control2: CGPoint(x: cx - 8.8 * s, y: hy + 9.0 * s))
                    p.addLine(to: CGPoint(x: cx - 3.5 * s, y: hy + 5.6 * s))
                    p.addCurve(to: CGPoint(x: cx, y: hy - 6.0 * s), control1: CGPoint(x: cx - 6.6 * s, y: hy + 3.0 * s), control2: CGPoint(x: cx - 6.2 * s, y: hy - 5.4 * s))
                    p.addCurve(to: CGPoint(x: cx + 3.5 * s, y: hy + 5.6 * s), control1: CGPoint(x: cx + 6.2 * s, y: hy - 5.4 * s), control2: CGPoint(x: cx + 6.6 * s, y: hy + 3.0 * s))
                    p.addLine(to: CGPoint(x: cx + 3.5 * s, y: hy + 8.4 * s))
                    p.addCurve(to: CGPoint(x: cx + 15.0 * s, y: baseY), control1: CGPoint(x: cx + 8.8 * s, y: hy + 9.0 * s), control2: CGPoint(x: cx + 13.8 * s, y: hy + 11.2 * s))
                    p.closeSubpath()
                }
            }
            let rims = Path { p in
                for (cx, hy, s, _) in specs {
                    p.move(to: CGPoint(x: cx - 4.8 * s, y: hy - 3.0 * s))
                    p.addQuadCurve(to: CGPoint(x: cx + 4.8 * s, y: hy - 3.0 * s), control: CGPoint(x: cx, y: hy - 6.5 * s))
                }
            }
            let details = Path { p in
                for (cx, hy, s, st) in specs {
                    if st == 1 {
                        p.move(to: CGPoint(x: cx + 3.4 * s, y: hy - 3.0 * s)); p.addLine(to: CGPoint(x: cx + 9.4 * s, y: hy - 1.2 * s)); p.addLine(to: CGPoint(x: cx + 3.8 * s, y: hy + 0.3 * s))
                    } else if st == 2 {
                        p.move(to: CGPoint(x: cx - 3.4 * s, y: hy - 3.0 * s)); p.addLine(to: CGPoint(x: cx - 9.4 * s, y: hy - 1.2 * s)); p.addLine(to: CGPoint(x: cx - 3.8 * s, y: hy + 0.3 * s))
                    } else if st == 3 {
                        p.move(to: CGPoint(x: cx - 4.8 * s, y: hy - 0.8 * s)); p.addQuadCurve(to: CGPoint(x: cx - 7.4 * s, y: hy + 7.6 * s), control: CGPoint(x: cx - 9.4 * s, y: hy + 2.2 * s))
                    } else if st == 4 {
                        p.move(to: CGPoint(x: cx + 4.8 * s, y: hy - 0.8 * s)); p.addQuadCurve(to: CGPoint(x: cx + 7.4 * s, y: hy + 7.6 * s), control: CGPoint(x: cx + 9.4 * s, y: hy + 2.2 * s))
                    } else if st == 5 {
                        p.move(to: CGPoint(x: cx - 7.0 * s, y: hy + 9.0 * s)); p.addQuadCurve(to: CGPoint(x: cx + 7.0 * s, y: hy + 9.0 * s), control: CGPoint(x: cx, y: hy + 13.8 * s))
                    } else if st == 6 {
                        p.addEllipse(in: CGRect(x: cx - 2.2 * s, y: hy - 8.6 * s, width: 4.4 * s, height: 4.2 * s))
                    }
                }
            }
            return ZStack {
                bodies.fill(fill)
                bodies.stroke(Color.white.opacity(strokeOp), style: StrokeStyle(lineWidth: sw, lineCap: .round, lineJoin: .round))
                rims.stroke(pink.opacity(0.46), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
                details.stroke(Color.white.opacity(0.50), style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
            }
        }

        func phone(x: CGFloat, y: CGFloat, tilt: Double, w: CGFloat = 5.0, h: CGFloat = 8.2, landscape: Bool = false) -> some View {
            let pw = landscape ? h : w
            let ph = landscape ? w : h
            return ZStack {
                Path { p in
                    p.move(to: CGPoint(x: x - pw * 0.42, y: y - ph * 0.42))
                    p.addLine(to: CGPoint(x: x + pw * 0.42, y: y - ph * 0.42))
                    p.addLine(to: CGPoint(x: x + pw * 1.15, y: y - ph * 1.85))
                    p.addLine(to: CGPoint(x: x - pw * 1.15, y: y - ph * 1.85))
                    p.closeSubpath()
                }
                .fill(pink.opacity(0.11))
                ZStack {
                    RoundedRectangle(cornerRadius: 1.1).fill(Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 19.0 / 255.0))
                        .overlay(RoundedRectangle(cornerRadius: 1.1).fill(pink.opacity(0.50)))
                        .overlay(RoundedRectangle(cornerRadius: 1.1).stroke(pink, lineWidth: 1.15))
                        .frame(width: pw, height: ph)
                    Circle().fill(Color.white.opacity(recOn ? 0.95 : 0.25))
                        .frame(width: 1.8, height: 1.8).offset(x: pw * 0.24, y: -ph * 0.24)
                }
                .rotationEffect(.degrees(tilt))
                .position(x: x, y: y)
            }
        }

        return ZStack {
            Rectangle().fill(Color(red: 8.0 / 255.0, green: 8.0 / 255.0, blue: 13.0 / 255.0).opacity(0.72))
                .frame(width: 320, height: 90).position(x: 160, y: 275)

            ZStack {
                crowdRow(row1L, baseY: 258, fill: Color(red: 14.0 / 255.0, green: 13.0 / 255.0, blue: 21.0 / 255.0), strokeOp: 0.44, sw: 1.1)
                Path { p in
                    p.move(to: CGPoint(x: 59, y: 242)); p.addLine(to: CGPoint(x: 64, y: 231)); p.addLine(to: CGPoint(x: 67, y: 222))
                    p.move(to: CGPoint(x: 100, y: 245)); p.addLine(to: CGPoint(x: 108, y: 234)); p.addLine(to: CGPoint(x: 114, y: 224))
                    p.move(to: CGPoint(x: 134, y: 245)); p.addLine(to: CGPoint(x: 138, y: 233)); p.addLine(to: CGPoint(x: 138, y: 223))
                }.stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                phone(x: 67, y: 219.5, tilt: 10, w: 4.6, h: 7.4)
                phone(x: 114, y: 220.5, tilt: 12, w: 4.8, h: 7.8)
                phone(x: 138, y: 220.0, tilt: 4, w: 4.8, h: 7.6, landscape: true)
            }
            .offset(y: bobA)

            ZStack {
                crowdRow(row1R, baseY: 258, fill: Color(red: 14.0 / 255.0, green: 13.0 / 255.0, blue: 21.0 / 255.0), strokeOp: 0.44, sw: 1.1)
                Path { p in
                    p.move(to: CGPoint(x: 168, y: 245)); p.addLine(to: CGPoint(x: 164, y: 234)); p.addLine(to: CGPoint(x: 161, y: 224))
                    p.move(to: CGPoint(x: 186, y: 245)); p.addLine(to: CGPoint(x: 189, y: 235)); p.addLine(to: CGPoint(x: 194, y: 225))
                    p.move(to: CGPoint(x: 219, y: 245)); p.addLine(to: CGPoint(x: 212, y: 234)); p.addLine(to: CGPoint(x: 207, y: 223))
                    p.move(to: CGPoint(x: 261, y: 244)); p.addLine(to: CGPoint(x: 257, y: 233)); p.addLine(to: CGPoint(x: 254, y: 222))
                }.stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                phone(x: 161, y: 220.5, tilt: -3, w: 4.8, h: 7.8)
                phone(x: 207, y: 220.0, tilt: -12, w: 4.8, h: 7.8)
                phone(x: 254, y: 219.5, tilt: -10, w: 4.6, h: 7.4)
            }
            .offset(y: bobB)

            ZStack {
                crowdRow(row2, baseY: 292, fill: Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 17.0 / 255.0), strokeOp: 0.52, sw: 1.2)
                Path { p in
                    p.move(to: CGPoint(x: 88, y: 269)); p.addLine(to: CGPoint(x: 92, y: 255)); p.addLine(to: CGPoint(x: 97, y: 244))
                    p.move(to: CGPoint(x: 114, y: 268)); p.addLine(to: CGPoint(x: 120, y: 256)); p.addLine(to: CGPoint(x: 126, y: 246))
                    p.move(to: CGPoint(x: 156, y: 270)); p.addLine(to: CGPoint(x: 159, y: 256)); p.addLine(to: CGPoint(x: 160, y: 245))
                    p.move(to: CGPoint(x: 188, y: 268)); p.addLine(to: CGPoint(x: 194, y: 256)); p.addLine(to: CGPoint(x: 199, y: 245))
                    p.move(to: CGPoint(x: 212, y: 269)); p.addLine(to: CGPoint(x: 207, y: 256)); p.addLine(to: CGPoint(x: 203, y: 245))
                    p.move(to: CGPoint(x: 236, y: 268)); p.addLine(to: CGPoint(x: 231, y: 255)); p.addLine(to: CGPoint(x: 228, y: 244))
                }.stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 1.95, lineCap: .round, lineJoin: .round))
                phone(x: 97, y: 240.5, tilt: 13, w: 5.4, h: 8.8)
                phone(x: 160, y: 241.5, tilt: 0, w: 5.4, h: 8.8, landscape: true)
                phone(x: 203, y: 241.0, tilt: -11, w: 5.4, h: 8.8)
                phone(x: 228, y: 240.5, tilt: -14, w: 5.4, h: 8.8)
            }
            .offset(y: bobC)

            ZStack {
                crowdRow(row3L, baseY: 322, fill: Color(red: 8.0 / 255.0, green: 8.0 / 255.0, blue: 13.0 / 255.0), strokeOp: 0.60, sw: 1.35)
                Path { p in
                    p.move(to: CGPoint(x: 115, y: 304)); p.addLine(to: CGPoint(x: 125, y: 289)); p.addLine(to: CGPoint(x: 133, y: 272))
                    p.move(to: CGPoint(x: 127, y: 306)); p.addLine(to: CGPoint(x: 130, y: 288)); p.addLine(to: CGPoint(x: 134, y: 274))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                phone(x: 134, y: 267.5, tilt: 10, w: 6.4, h: 10.4)
            }
            .offset(y: bobB * 0.85)
            .rotationEffect(.degrees(tiltA * 0.4), anchor: UnitPoint(x: 0.35, y: 1.0))

            ZStack {
                crowdRow(row3R, baseY: 322, fill: Color(red: 8.0 / 255.0, green: 8.0 / 255.0, blue: 13.0 / 255.0), strokeOp: 0.60, sw: 1.35)
                Path { p in
                    p.move(to: CGPoint(x: 167, y: 306)); p.addLine(to: CGPoint(x: 174, y: 289)); p.addLine(to: CGPoint(x: 180, y: 274))
                    p.move(to: CGPoint(x: 196, y: 306)); p.addLine(to: CGPoint(x: 191, y: 289)); p.addLine(to: CGPoint(x: 188, y: 274))
                    p.move(to: CGPoint(x: 205, y: 304)); p.addLine(to: CGPoint(x: 198, y: 290)); p.addLine(to: CGPoint(x: 195, y: 280))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                phone(x: 184, y: 269.0, tilt: -6, w: 6.6, h: 10.8, landscape: true)
            }
            .offset(y: bobA * 0.85)
            .rotationEffect(.degrees(tiltB * 0.4), anchor: UnitPoint(x: 0.65, y: 1.0))

            Text("HA").font(.system(size: 7.2, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 108, y: 226 - CGFloat(lp1 * 12.0)).opacity(laughEnv * sin(lp1 * .pi))
            Text("HA").font(.system(size: 7.2, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 212, y: 226 - CGFloat(lp2 * 12.0)).opacity(laughEnv * sin(lp2 * .pi))
            Text("HA").font(.system(size: 8.2, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 160, y: 272 - CGFloat(lp3 * 13.0)).opacity(laughEnv * sin(lp3 * .pi))

            Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .position(x: 114, y: 220).scaleEffect(0.3 + 0.85 * f1).opacity(f1)
            Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(pink)
                .position(x: 207, y: 220).scaleEffect(0.3 + 0.85 * f2).opacity(f2)
            Image(systemName: "sparkle").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                .position(x: 160, y: 241).scaleEffect(0.3 + 0.8 * f3).opacity(f3)
            Image(systemName: "sparkle").font(.system(size: 12, weight: .bold)).foregroundStyle(pink)
                .position(x: 134, y: 267).scaleEffect(0.3 + 0.85 * f4).opacity(f4)
        }
    }
    private func yankCues(_ pose: AirplaneChallengeTiming) -> some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 16, y: 76)); p.addLine(to: CGPoint(x: 16, y: 98))
                p.move(to: CGPoint(x: 11.5, y: 93)); p.addLine(to: CGPoint(x: 16, y: 99)); p.addLine(to: CGPoint(x: 20.5, y: 93))
                p.move(to: CGPoint(x: 104, y: 76)); p.addLine(to: CGPoint(x: 104, y: 98))
                p.move(to: CGPoint(x: 99.5, y: 93)); p.addLine(to: CGPoint(x: 104, y: 99)); p.addLine(to: CGPoint(x: 108.5, y: 93))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            .opacity(pose.downArrowOpacity)
            .offset(y: pose.downArrowOffsetY)

            Path { p in
                p.move(to: CGPoint(x: 36, y: 80)); p.addLine(to: CGPoint(x: 36, y: 116))
                p.move(to: CGPoint(x: 42, y: 94)); p.addLine(to: CGPoint(x: 42, y: 128))
                p.move(to: CGPoint(x: 78, y: 94)); p.addLine(to: CGPoint(x: 78, y: 128))
                p.move(to: CGPoint(x: 84, y: 80)); p.addLine(to: CGPoint(x: 84, y: 116))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            .opacity(pose.yankStreaksOpacity)
            .offset(y: pose.yankStreaksOffsetY)
        }
    }

    private func kickArcs(_ pose: AirplaneChallengeTiming) -> some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 29, y: 152))
                p.addQuadCurve(to: CGPoint(x: 28, y: 129), control: CGPoint(x: 24, y: 140))
                p.move(to: CGPoint(x: 24.5, y: 133.5)); p.addLine(to: CGPoint(x: 28, y: 128.5)); p.addLine(to: CGPoint(x: 31.2, y: 134))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
            .opacity(pose.leftKickArcOpacity)
            .offset(y: pose.leftKickArcY)

            Path { p in
                p.move(to: CGPoint(x: 91, y: 152))
                p.addQuadCurve(to: CGPoint(x: 92, y: 129), control: CGPoint(x: 96, y: 140))
                p.move(to: CGPoint(x: 88.8, y: 134)); p.addLine(to: CGPoint(x: 92, y: 128.5)); p.addLine(to: CGPoint(x: 95.5, y: 133.5))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
            .opacity(pose.rightKickArcOpacity)
            .offset(y: pose.rightKickArcY)
        }
    }

    private func hipsAndLegs(_ pose: AirplaneChallengeTiming) -> some View {
        ZStack {
            // Pelvis & V-line
            Group {
                Path { p in
                    p.move(to: CGPoint(x: 49.6, y: 69.4)); p.addCurve(to: CGPoint(x: 37.8, y: 86.5), control1: CGPoint(x: 44.8, y: 74.4), control2: CGPoint(x: 37.8, y: 79.8))
                    p.move(to: CGPoint(x: 70.4, y: 69.4)); p.addCurve(to: CGPoint(x: 82.2, y: 86.5), control1: CGPoint(x: 75.2, y: 74.4), control2: CGPoint(x: 82.2, y: 79.8))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))

                Path { p in
                    p.move(to: CGPoint(x: 50.5, y: 79)); p.addCurve(to: CGPoint(x: 58.2, y: 90.8), control1: CGPoint(x: 53.4, y: 83.2), control2: CGPoint(x: 55.8, y: 87))
                    p.move(to: CGPoint(x: 69.5, y: 79)); p.addCurve(to: CGPoint(x: 61.8, y: 90.8), control1: CGPoint(x: 66.6, y: 83.2), control2: CGPoint(x: 64.2, y: 87))
                }
                .stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 1.85, lineCap: .round))

                Path { p in
                    p.move(to: CGPoint(x: 60, y: 86.8)); p.addLine(to: CGPoint(x: 60, y: 90.8))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

                Path { p in
                    p.move(to: CGPoint(x: 58.2, y: 90.8)); p.addQuadCurve(to: CGPoint(x: 61.8, y: 90.8), control: CGPoint(x: 60, y: 92.5))
                }
                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
            .compositingGroup()
            .opacity(0.46)

            // Left leg (kicking up)
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 37.8, y: 86.5))
                    p.addCurve(to: CGPoint(x: 45.8, y: 118.5), control1: CGPoint(x: 37.8, y: 97.5), control2: CGPoint(x: 41.6, y: 108.5))
                    p.addCurve(to: CGPoint(x: 48.6, y: 151.5), control1: CGPoint(x: 44.4, y: 129.5), control2: CGPoint(x: 46.2, y: 141.5))
                    p.addLine(to: CGPoint(x: 47.8, y: 158))
                    p.addQuadCurve(to: CGPoint(x: 53.5, y: 158), control: CGPoint(x: 50.6, y: 160.2))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 58.2, y: 90.8))
                    p.addCurve(to: CGPoint(x: 55.2, y: 118.5), control1: CGPoint(x: 56.2, y: 101.5), control2: CGPoint(x: 55.4, y: 110.5))
                    p.addCurve(to: CGPoint(x: 53.8, y: 151.5), control1: CGPoint(x: 56.4, y: 129.5), control2: CGPoint(x: 55.4, y: 141))
                    p.addLine(to: CGPoint(x: 53.5, y: 158))
                }
                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
            .compositingGroup()
            .opacity(0.46)
            .frame(width: 120, height: 164)
            .scaleEffect(x: 1.0, y: pose.leftLegScaleY, anchor: UnitPoint(x: 48.0 / 120.0, y: 88.0 / 164.0))
            .rotationEffect(.degrees(pose.leftLegAngle), anchor: UnitPoint(x: 48.0 / 120.0, y: 88.0 / 164.0))
            .offset(x: pose.leftLegOffsetX, y: pose.leftLegOffsetY)

            // Right leg (alternating kick up)
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 82.2, y: 86.5))
                    p.addCurve(to: CGPoint(x: 74.2, y: 118.5), control1: CGPoint(x: 82.2, y: 97.5), control2: CGPoint(x: 78.4, y: 108.5))
                    p.addCurve(to: CGPoint(x: 71.4, y: 151.5), control1: CGPoint(x: 75.6, y: 129.5), control2: CGPoint(x: 73.8, y: 141.5))
                    p.addLine(to: CGPoint(x: 72.2, y: 158))
                    p.addQuadCurve(to: CGPoint(x: 66.5, y: 158), control: CGPoint(x: 69.4, y: 160.2))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 61.8, y: 90.8))
                    p.addCurve(to: CGPoint(x: 64.8, y: 118.5), control1: CGPoint(x: 63.8, y: 101.5), control2: CGPoint(x: 64.6, y: 110.5))
                    p.addCurve(to: CGPoint(x: 66.2, y: 151.5), control1: CGPoint(x: 63.6, y: 129.5), control2: CGPoint(x: 64.6, y: 141))
                    p.addLine(to: CGPoint(x: 66.5, y: 158))
                }
                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            }
            .compositingGroup()
            .opacity(0.46)
            .frame(width: 120, height: 164)
            .scaleEffect(x: 1.0, y: pose.rightLegScaleY, anchor: UnitPoint(x: 72.0 / 120.0, y: 88.0 / 164.0))
            .rotationEffect(.degrees(pose.rightLegAngle), anchor: UnitPoint(x: 72.0 / 120.0, y: 88.0 / 164.0))
            .offset(x: pose.rightLegOffsetX, y: pose.rightLegOffsetY)
        }
    }

    private func upperTorsoGroup(_ pose: AirplaneChallengeTiming) -> some View {
        ZStack {
            // Broomstick locked behind shoulders
            Group {
                Path { p in p.move(to: CGPoint(x: 6, y: 37.5)); p.addLine(to: CGPoint(x: 102, y: 37.5)) }
                    .stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                let collar = Path { p in
                    p.move(to: CGPoint(x: 101.5, y: 34.5)); p.addLine(to: CGPoint(x: 106.5, y: 33.5))
                    p.addLine(to: CGPoint(x: 106.5, y: 41.5)); p.addLine(to: CGPoint(x: 101.5, y: 40.5)); p.closeSubpath()
                }
                collar.fill(pink.opacity(0.45))
                collar.stroke(pink, style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                let bristles = Path { p in
                    p.move(to: CGPoint(x: 106.5, y: 33.5)); p.addLine(to: CGPoint(x: 116.5, y: 30.5))
                    p.addLine(to: CGPoint(x: 117.5, y: 44.5)); p.addLine(to: CGPoint(x: 106.5, y: 41.5)); p.closeSubpath()
                }
                bristles.fill(pink.opacity(0.22))
                bristles.stroke(pink, style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 107.5, y: 36)); p.addLine(to: CGPoint(x: 116.2, y: 34.5))
                    p.move(to: CGPoint(x: 107.5, y: 38.5)); p.addLine(to: CGPoint(x: 116.8, y: 38.5))
                    p.move(to: CGPoint(x: 107.5, y: 40.5)); p.addLine(to: CGPoint(x: 116.2, y: 42))
                }
                .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
            }

            // Upper silhouette: hair, head, T-pose arms, bust & cinched waist
            Group {
                Path { p in
                    p.move(to: CGPoint(x: 60, y: 14.6))
                    p.addCurve(to: CGPoint(x: 50.2, y: 26.5), control1: CGPoint(x: 52, y: 14.6), control2: CGPoint(x: 49.8, y: 19.6))
                    p.addCurve(to: CGPoint(x: 44.4, y: 50.5), control1: CGPoint(x: 49.4, y: 34), control2: CGPoint(x: 46.8, y: 41.5))
                    p.move(to: CGPoint(x: 60, y: 14.6))
                    p.addCurve(to: CGPoint(x: 69.8, y: 26.5), control1: CGPoint(x: 68, y: 14.6), control2: CGPoint(x: 70.2, y: 19.6))
                    p.addCurve(to: CGPoint(x: 75.6, y: 50.5), control1: CGPoint(x: 70.6, y: 34), control2: CGPoint(x: 73.2, y: 41.5))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

                Path { p in
                    p.move(to: CGPoint(x: 54, y: 18.2)); p.addCurve(to: CGPoint(x: 50.4, y: 40), control1: CGPoint(x: 52.4, y: 23.5), control2: CGPoint(x: 51.8, y: 31.2))
                    p.move(to: CGPoint(x: 66, y: 18.2)); p.addCurve(to: CGPoint(x: 69.6, y: 40), control1: CGPoint(x: 67.6, y: 23.5), control2: CGPoint(x: 68.2, y: 31.2))
                    p.move(to: CGPoint(x: 55, y: 18.5)); p.addQuadCurve(to: CGPoint(x: 61.5, y: 18.1), control: CGPoint(x: 58.5, y: 20.6))
                    p.addQuadCurve(to: CGPoint(x: 65.4, y: 18.9), control: CGPoint(x: 63.8, y: 20.1))
                }
                .stroke(Color(white: 0.90), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))

                Path { p in
                    p.move(to: CGPoint(x: 54.6, y: 22.8))
                    p.addCurve(to: CGPoint(x: 65.4, y: 22.8), control1: CGPoint(x: 54.6, y: 16.5), control2: CGPoint(x: 65.4, y: 16.5))
                    p.addCurve(to: CGPoint(x: 60, y: 30.6), control1: CGPoint(x: 65.4, y: 27.8), control2: CGPoint(x: 63, y: 30.6))
                    p.addCurve(to: CGPoint(x: 54.6, y: 22.8), control1: CGPoint(x: 57, y: 30.6), control2: CGPoint(x: 54.6, y: 27.8))
                    p.closeSubpath()
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))

                Path { p in
                    p.move(to: CGPoint(x: 57.2, y: 30.2))
                    p.addCurve(to: CGPoint(x: 46, y: 35), control1: CGPoint(x: 55, y: 33), control2: CGPoint(x: 51, y: 34.5))
                    p.addLine(to: CGPoint(x: 23, y: 35.4))
                    p.addCurve(to: CGPoint(x: 23, y: 39.6), control1: CGPoint(x: 19.5, y: 35.4), control2: CGPoint(x: 19.5, y: 39.6))
                    p.addLine(to: CGPoint(x: 45.6, y: 42.2))
                    p.move(to: CGPoint(x: 48.2, y: 57.8))
                    p.addCurve(to: CGPoint(x: 50.4, y: 67.0), control1: CGPoint(x: 49.4, y: 61.5), control2: CGPoint(x: 50.5, y: 64.8))
                    p.addCurve(to: CGPoint(x: 49.0, y: 71.8), control1: CGPoint(x: 50.0, y: 68.8), control2: CGPoint(x: 49.6, y: 70.2))

                    p.move(to: CGPoint(x: 62.8, y: 30.2))
                    p.addCurve(to: CGPoint(x: 74, y: 35), control1: CGPoint(x: 65, y: 33), control2: CGPoint(x: 69, y: 34.5))
                    p.addLine(to: CGPoint(x: 97, y: 35.4))
                    p.addCurve(to: CGPoint(x: 97, y: 39.6), control1: CGPoint(x: 100.5, y: 35.4), control2: CGPoint(x: 100.5, y: 39.6))
                    p.addLine(to: CGPoint(x: 74.4, y: 42.2))
                    p.move(to: CGPoint(x: 71.8, y: 57.8))
                    p.addCurve(to: CGPoint(x: 69.6, y: 67.0), control1: CGPoint(x: 70.6, y: 61.5), control2: CGPoint(x: 69.5, y: 64.8))
                    p.addCurve(to: CGPoint(x: 71.0, y: 71.8), control1: CGPoint(x: 70.0, y: 68.8), control2: CGPoint(x: 70.4, y: 70.2))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))

                let bustPhase = (pose.struggleCycle * 2.0) * .pi * 2.0
                let bustJiggleY = CGFloat(-abs(sin(bustPhase))) * 1.8 - pose.bodyJoltY * 0.45
                let bustJiggleX = -pose.hipShiftX * 0.45
                let bustSX = CGFloat(1.0) - bustJiggleY * 0.026
                let bustSY = CGFloat(1.0) + bustJiggleY * 0.034
                let bustDeg = -pose.hipAngle * 0.45

                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 45.6, y: 42.2)); p.addCurve(to: CGPoint(x: 59.0, y: 52.8), control1: CGPoint(x: 37.8, y: 55.2), control2: CGPoint(x: 50.6, y: 64.2))
                        p.move(to: CGPoint(x: 74.4, y: 42.2)); p.addCurve(to: CGPoint(x: 61.0, y: 52.8), control1: CGPoint(x: 82.2, y: 55.2), control2: CGPoint(x: 69.4, y: 64.2))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))

                    Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 48.8, y: 54.2)
                    Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 71.2, y: 54.2)
                }
                .scaleEffect(x: bustSX, y: bustSY, anchor: UnitPoint(x: 0.5, y: 48.0 / 164.0))
                .rotationEffect(.degrees(bustDeg), anchor: UnitPoint(x: 0.5, y: 48.0 / 164.0))
                .offset(x: bustJiggleX, y: bustJiggleY)
                Circle().fill(Color.white).frame(width: 2.3, height: 2.3).position(x: 60, y: 71.0)
            }
            .compositingGroup()
            .opacity(0.46)

            let topPhase = (pose.struggleCycle * 2.0) * .pi * 2.0
            let topJiggleY = CGFloat(-abs(sin(topPhase))) * 1.8 - pose.bodyJoltY * 0.45
            let topJiggleX = -pose.hipShiftX * 0.45
            let topSX = CGFloat(1.0) - topJiggleY * 0.026
            let topSY = CGFloat(1.0) + topJiggleY * 0.034
            let topDeg = -pose.hipAngle * 0.45

            // Cheek blush & optional shirt overlay (move locked with upper torso + struggle jiggle!)
            AirplaneBlushView(pink: pink, opacity: pose.blushOpacity)
            AirplaneTopOverlayView(variant: variant, pink: pink)
                .scaleEffect(x: topSX, y: topSY, anchor: UnitPoint(x: 0.5, y: 48.0 / 164.0))
                .rotationEffect(.degrees(topDeg), anchor: UnitPoint(x: 0.5, y: 48.0 / 164.0))
                .offset(x: topJiggleX, y: topJiggleY)

            // Wrist ties + strain arcs
            Path { p in
                for x in [26.0, 36.0, 84.0, 94.0] {
                    p.move(to: CGPoint(x: x, y: 34.2)); p.addLine(to: CGPoint(x: x, y: 40.8))
                }
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 22.5, y: 30.8)); p.addQuadCurve(to: CGPoint(x: 29.5, y: 30.8), control: CGPoint(x: 26.0, y: 28.4))
                p.move(to: CGPoint(x: 22.5, y: 44.2)); p.addQuadCurve(to: CGPoint(x: 29.5, y: 44.2), control: CGPoint(x: 26.0, y: 46.6))
                p.move(to: CGPoint(x: 90.5, y: 30.8)); p.addQuadCurve(to: CGPoint(x: 97.5, y: 30.8), control: CGPoint(x: 94.0, y: 28.4))
                p.move(to: CGPoint(x: 90.5, y: 44.2)); p.addQuadCurve(to: CGPoint(x: 97.5, y: 44.2), control: CGPoint(x: 94.0, y: 46.6))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            .opacity(pose.strainOpacity)
        }
        .frame(width: 120, height: 164)
        .scaleEffect(x: 1.0, y: pose.upperScaleY, anchor: UnitPoint(x: 0.5, y: 72.0 / 164.0))
        .rotationEffect(.degrees(pose.upperAngle), anchor: UnitPoint(x: 0.5, y: 72.0 / 164.0))
        .offset(x: pose.upperOffsetX, y: pose.upperOffsetY)
    }
}

private struct AnklePoolStandoutSceneView: View {
    let variant: PantsPullLoadingView.LoadingVariant
    let pink: Color
    private let darkFill = Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0)

    private struct YankAnim {
        let yank: CGFloat
        let upOpacity: Double
        let poolOpacity: Double
        let poolBounceY: CGFloat
        let handOffsetX: CGFloat
        let handOffsetY: CGFloat
        let handOpacity: Double
        let streaksOpacity: Double
        let streaksOffsetY: CGFloat
        let startleJump: CGFloat
        let blushOpacity: Double
        let afterEnv: CGFloat
    }

    private func smooth01(_ edge0: Double, _ edge1: Double, _ x: Double) -> Double {
        let u = min(1.0, max(0.0, (x - edge0) / max(0.0001, edge1 - edge0)))
        return u * u * (3.0 - 2.0 * u)
    }

    private func evaluateYank(cycle c: Double, start: Double) -> YankAnim {
        let yStart = start
        let yEnd = start + 0.09
        let yankP = smooth01(yStart, yEnd, c)
        let resetFade = smooth01(0.92, 0.96, c)
        let upOp = (1.0 - smooth01(yEnd - 0.01, yEnd + 0.03, c)) + resetFade
        let poolIn = smooth01(yEnd - 0.02, yEnd + 0.02, c)
        let poolOut = 1.0 - smooth01(0.90, 0.95, c)
        let poolOp = poolIn * poolOut
        let slam = (c > yEnd - 0.01 && c < yEnd + 0.05) ? CGFloat(sin(((c - (yEnd - 0.01)) / 0.06) * .pi)) * 2.0 : 0.0

        let handIn = smooth01(max(0, yStart - 0.07), max(0.01, yStart - 0.02), c)
        let handOut = 1.0 - smooth01(yEnd, yEnd + 0.06, c)
        let handOp = handIn * handOut
        let handX = CGFloat((1.0 - handIn) * -12.0 + yankP * 3.5 + (1.0 - handOut) * -12.0)
        let handY = CGFloat(yankP * 60.0)

        let streakIn = smooth01(yStart, yStart + 0.04, c)
        let streakOut = 1.0 - smooth01(yEnd, yEnd + 0.07, c)
        let streakOp = streakIn * streakOut
        let streakY = CGFloat(-6.0 + smooth01(yStart, yEnd + 0.07, c) * 34.0)

        let startle: CGFloat = (c > yStart + 0.01 && c < yEnd + 0.02)
            ? -3.6 * CGFloat(sin(((c - (yStart + 0.01)) / max(0.01, (yEnd + 0.02) - (yStart + 0.01))) * .pi))
            : 0.0
        let blush = 0.96 * smooth01(yStart + 0.03, yEnd + 0.03, c) * (1.0 - smooth01(0.90, 0.96, c))
        let after = CGFloat(smooth01(yEnd, yEnd + 0.05, c) * (1.0 - smooth01(0.88, 0.94, c)))

        return YankAnim(
            yank: CGFloat(yankP),
            upOpacity: min(1.0, upOp),
            poolOpacity: poolOp,
            poolBounceY: slam,
            handOffsetX: handX,
            handOffsetY: handY,
            handOpacity: handOp,
            streaksOpacity: streakOp,
            streaksOffsetY: streakY,
            startleJump: startle,
            blushOpacity: blush,
            afterEnv: after
        )
    }

    var body: some View {
        VFThrottledAnimationTimeline(fps: 30.0) { date in
            let t = date.timeIntervalSinceReferenceDate
            Group {
                switch variant {
                case .elevatorReveal:
                    elevatorScene(t: t)
                case .treadmillShuffle:
                    ZStack {
                        fullBleedGymBackdrop(t: t)
                        gymMidgroundWatchers(t: t)
                        treadmillScene(t: t)
                            .frame(width: 120, height: 164)
                            .scaleEffect(1.02)
                            .position(x: 160, y: 162)
                        fullBleedGymForeground(t: t)
                    }
                    .frame(width: 320, height: 320)
                    .clipped()
                case .waitressTray:
                    ZStack {
                        fullBleedMovingLoungeBackdrop(t: t)
                        waitressScene(t: t)
                            .frame(width: 120, height: 164)
                            .scaleEffect(1.02)
                            .position(x: 160, y: 162)
                    }
                    .frame(width: 320, height: 320)
                    .clipped()
                case .afroHoldup:
                    ZStack {
                        fullBleedMovingCityBlockBackdrop(t: t)
                        afroHoldupScene(t: t)
                            .frame(width: 120, height: 164)
                            .scaleEffect(1.02)
                            .position(x: 160, y: 162)
                    }
                    .frame(width: 320, height: 320)
                    .clipped()
                case .afroTwerk:
                    ZStack {
                        fullBleedCityBlockBackdrop(t: t)
                        cityBlockMidgroundWatchers(t: t)
                        afroTwerkScene(t: t)
                            .frame(width: 120, height: 164)
                            .scaleEffect(1.02)
                            .position(x: 160, y: 162)
                        fullBleedCityBlockForeground(t: t)
                    }
                    .frame(width: 320, height: 320)
                    .clipped()
                case .streetDressTie:
                    ZStack {
                        fullBleedMovingStreetBackdrop(t: t, forDressTie: true)
                        streetDressTieScene(t: t)
                            .frame(width: 120, height: 164)
                            .scaleEffect(1.02)
                            .position(x: 160, y: 162)
                    }
                    .frame(width: 320, height: 320)
                    .clipped()
                case .blindfoldWaddle:
                    ZStack {
                        fullBleedMovingStreetBackdrop(t: t, forDressTie: false)
                        blindfoldWaddleScene(t: t)
                            .frame(width: 120, height: 164)
                            .scaleEffect(1.02)
                            .position(x: 160, y: 162)
                    }
                    .frame(width: 320, height: 320)
                    .clipped()
                case .classroomAnkleSquats:
                    classroomAnkleSquatsScene(t: t)
                default:
                    ZStack {
                        fullBleedMarketBackdrop(t: t)
                        marketMidgroundWatchers(t: t)
                        cartScene(t: t)
                            .frame(width: 120, height: 164)
                            .scaleEffect(1.02)
                            .position(x: 160, y: 162)
                        fullBleedMarketForeground(t: t)
                    }
                    .frame(width: 320, height: 320)
                    .clipped()
                }
            }
            .frame(width: variant.isFullBleed ? 320 : 120, height: variant.isFullBleed ? 320 : 164)
            .clipped()
        }
    }

    private func yankStreaksView(_ ya: YankAnim) -> some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 29, y: 80)); p.addLine(to: CGPoint(x: 29, y: 98))
                p.move(to: CGPoint(x: 25.5, y: 93.5)); p.addLine(to: CGPoint(x: 29, y: 99)); p.addLine(to: CGPoint(x: 32.5, y: 93.5))
                p.move(to: CGPoint(x: 91, y: 80)); p.addLine(to: CGPoint(x: 91, y: 98))
                p.move(to: CGPoint(x: 87.5, y: 93.5)); p.addLine(to: CGPoint(x: 91, y: 99)); p.addLine(to: CGPoint(x: 94.5, y: 93.5))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 36, y: 82)); p.addLine(to: CGPoint(x: 36, y: 116))
                p.move(to: CGPoint(x: 41, y: 92)); p.addLine(to: CGPoint(x: 41, y: 124))
                p.move(to: CGPoint(x: 79, y: 92)); p.addLine(to: CGPoint(x: 79, y: 124))
                p.move(to: CGPoint(x: 84, y: 82)); p.addLine(to: CGPoint(x: 84, y: 116))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
        }
        .offset(y: ya.streaksOffsetY)
        .opacity(ya.streaksOpacity)
    }

    private func pantsAndHandsView(_ ya: YankAnim, sway: CGFloat, yShift: CGFloat = 0, poolYShift: CGFloat = 0, isRear: Bool = false) -> some View {
        let upPath = Path { p in
            p.move(to: CGPoint(x: 43.2, y: 75.0 + yShift))
            p.addQuadCurve(to: CGPoint(x: 76.8, y: 75.0 + yShift), control: CGPoint(x: 60, y: 79.8 + yShift))
            p.addCurve(to: CGPoint(x: 80.2, y: 98.8 + yShift), control1: CGPoint(x: 81.6, y: 80.6 + yShift), control2: CGPoint(x: 82.6, y: 88.0 + yShift))
            p.addCurve(to: CGPoint(x: 74.8, y: 134.0 + yShift), control1: CGPoint(x: 78.0, y: 108.8 + yShift), control2: CGPoint(x: 76.0, y: 121.0 + yShift))
            p.addLine(to: CGPoint(x: 64.4, y: 134.0 + yShift)); p.addLine(to: CGPoint(x: 60, y: 95.0 + yShift)); p.addLine(to: CGPoint(x: 55.6, y: 134.0 + yShift))
            p.addLine(to: CGPoint(x: 45.2, y: 134.0 + yShift))
            p.addCurve(to: CGPoint(x: 39.8, y: 98.8 + yShift), control1: CGPoint(x: 44.0, y: 121.0 + yShift), control2: CGPoint(x: 42.0, y: 108.8 + yShift))
            p.addCurve(to: CGPoint(x: 43.2, y: 75.0 + yShift), control1: CGPoint(x: 37.4, y: 88.0 + yShift), control2: CGPoint(x: 38.4, y: 80.6 + yShift))
            p.closeSubpath()
        }
        let handL = Path { p in
            p.move(to: CGPoint(x: 39.5, y: 73.2 + yShift))
            p.addCurve(to: CGPoint(x: 49.4, y: 74.6 + yShift), control1: CGPoint(x: 42.2, y: 71.2 + yShift), control2: CGPoint(x: 47.4, y: 71.8 + yShift))
            p.addLine(to: CGPoint(x: 49.6, y: 80.8 + yShift))
            p.addCurve(to: CGPoint(x: 39.6, y: 80.2 + yShift), control1: CGPoint(x: 47.2, y: 82.8 + yShift), control2: CGPoint(x: 42.2, y: 82.8 + yShift))
            p.closeSubpath()
        }
        let handR = Path { p in
            p.move(to: CGPoint(x: 80.5, y: 73.2 + yShift))
            p.addCurve(to: CGPoint(x: 70.6, y: 74.6 + yShift), control1: CGPoint(x: 77.8, y: 71.2 + yShift), control2: CGPoint(x: 72.6, y: 71.8 + yShift))
            p.addLine(to: CGPoint(x: 70.4, y: 80.8 + yShift))
            p.addCurve(to: CGPoint(x: 80.4, y: 80.2 + yShift), control1: CGPoint(x: 72.8, y: 82.8 + yShift), control2: CGPoint(x: 77.8, y: 82.8 + yShift))
            p.closeSubpath()
        }

        return ZStack {
            ZStack {
                upPath.fill(darkFill.opacity(0.90))
                upPath.fill(pink.opacity(0.30))
                upPath.stroke(pink, style: StrokeStyle(lineWidth: 2.35, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 43.5, y: 78.6 + yShift))
                    p.addQuadCurve(to: CGPoint(x: 76.5, y: 78.6 + yShift), control: CGPoint(x: 60, y: 83.2 + yShift))
                }
                .stroke(Color.white.opacity(0.78), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                if isRear {
                    Path { p in
                        p.move(to: CGPoint(x: 44.6, y: 83.4 + yShift)); p.addLine(to: CGPoint(x: 55.2, y: 83.4 + yShift))
                        p.addLine(to: CGPoint(x: 54.4, y: 91.6 + yShift)); p.addQuadCurve(to: CGPoint(x: 45.2, y: 91.6 + yShift), control: CGPoint(x: 49.8, y: 94.2 + yShift)); p.closeSubpath()
                        p.move(to: CGPoint(x: 64.8, y: 83.4 + yShift)); p.addLine(to: CGPoint(x: 75.4, y: 83.4 + yShift))
                        p.addLine(to: CGPoint(x: 74.8, y: 91.6 + yShift)); p.addQuadCurve(to: CGPoint(x: 65.6, y: 91.6 + yShift), control: CGPoint(x: 70.2, y: 94.2 + yShift)); p.closeSubpath()
                        p.move(to: CGPoint(x: 60, y: 80.2 + yShift)); p.addLine(to: CGPoint(x: 60, y: 94.5 + yShift))
                    }
                    .stroke(Color.white.opacity(0.56), style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
                } else {
                    Circle().fill(Color.white).frame(width: 3.0, height: 3.0).position(x: 60, y: 80.7 + yShift)
                }
            }
            .frame(width: 120, height: 164)
            .scaleEffect(x: 1.0 - ya.yank * 0.14, y: 1.0 - ya.yank * 0.69, anchor: UnitPoint(x: 0.5, y: 134.0 / 164.0))
            .offset(y: ya.yank * 21.0)
            .opacity(ya.upOpacity)

            pooledPantsView(yShift: poolYShift)
                .offset(x: -sway * 1.0 * ya.afterEnv, y: ya.poolBounceY - abs(sway) * 0.9 * ya.afterEnv)
                .rotationEffect(.degrees(Double(-sway * ya.afterEnv) * 2.8), anchor: UnitPoint(x: 0.5, y: (146.0 + poolYShift) / 164.0))
                .opacity(ya.poolOpacity)

            ZStack {
                handL.fill(darkFill)
                handL.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 43.2, y: 73.8 + yShift)); p.addLine(to: CGPoint(x: 48.2, y: 75.2 + yShift))
                    p.move(to: CGPoint(x: 43.0, y: 77.0 + yShift)); p.addLine(to: CGPoint(x: 48.6, y: 77.6 + yShift))
                    p.move(to: CGPoint(x: 43.4, y: 80.0 + yShift)); p.addLine(to: CGPoint(x: 48.0, y: 79.8 + yShift))
                }
                .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
            }
            .offset(x: ya.handOffsetX, y: ya.handOffsetY)
            .opacity(ya.handOpacity)

            ZStack {
                handR.fill(darkFill)
                handR.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 76.8, y: 73.8 + yShift)); p.addLine(to: CGPoint(x: 71.8, y: 75.2 + yShift))
                    p.move(to: CGPoint(x: 77.0, y: 77.0 + yShift)); p.addLine(to: CGPoint(x: 71.4, y: 77.6 + yShift))
                    p.move(to: CGPoint(x: 76.6, y: 80.0 + yShift)); p.addLine(to: CGPoint(x: 72.0, y: 79.8 + yShift))
                }
                .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
            }
            .offset(x: -ya.handOffsetX, y: ya.handOffsetY)
            .opacity(ya.handOpacity)
        }
    }

    private func pooledPantsView(yShift: CGFloat = 0) -> some View {
        let body = Path { p in
            p.move(to: CGPoint(x: 44.5, y: 136.5 + yShift))
            p.addQuadCurve(to: CGPoint(x: 75.5, y: 136.5 + yShift), control: CGPoint(x: 60, y: 141.2 + yShift))
            p.addCurve(to: CGPoint(x: 76.4, y: 152.8 + yShift), control1: CGPoint(x: 78.2, y: 140.4 + yShift), control2: CGPoint(x: 78.6, y: 146.5 + yShift))
            p.addQuadCurve(to: CGPoint(x: 60.0, y: 153.2 + yShift), control: CGPoint(x: 68.2, y: 155.6 + yShift))
            p.addQuadCurve(to: CGPoint(x: 43.6, y: 152.8 + yShift), control: CGPoint(x: 51.8, y: 155.6 + yShift))
            p.addCurve(to: CGPoint(x: 44.5, y: 136.5 + yShift), control1: CGPoint(x: 41.4, y: 146.5 + yShift), control2: CGPoint(x: 41.8, y: 140.4 + yShift))
            p.closeSubpath()
        }
        return ZStack {
            body.fill(darkFill.opacity(0.94))
            body.fill(pink.opacity(0.34))
            body.stroke(pink, style: StrokeStyle(lineWidth: 2.15, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 45.0, y: 139.2 + yShift))
                p.addQuadCurve(to: CGPoint(x: 75.0, y: 139.2 + yShift), control: CGPoint(x: 60, y: 143.6 + yShift))
            }
            .stroke(Color.white.opacity(0.82), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 43.8, y: 144.2 + yShift))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: 144.6 + yShift), control: CGPoint(x: 52.0, y: 147.2 + yShift))
                p.addQuadCurve(to: CGPoint(x: 76.2, y: 144.2 + yShift), control: CGPoint(x: 68.0, y: 147.2 + yShift))
                p.move(to: CGPoint(x: 44.2, y: 149.2 + yShift))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: 149.4 + yShift), control: CGPoint(x: 52.0, y: 151.8 + yShift))
                p.addQuadCurve(to: CGPoint(x: 75.8, y: 149.2 + yShift), control: CGPoint(x: 68.0, y: 151.8 + yShift))
            }
            .stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            Circle().fill(Color.white).frame(width: 2.8, height: 2.8).position(x: 60, y: 141.4 + yShift)
        }
    }

    private func skimpyBraView(yShift: CGFloat = 0) -> some View {
        let cups = Path { p in
            p.move(to: CGPoint(x: 51.0, y: 44.6 + yShift))
            p.addCurve(to: CGPoint(x: 46.8, y: 56.6 + yShift), control1: CGPoint(x: 46.4, y: 47.0 + yShift), control2: CGPoint(x: 44.4, y: 52.2 + yShift))
            p.addQuadCurve(to: CGPoint(x: 59.0, y: 54.2 + yShift), control: CGPoint(x: 53.0, y: 59.0 + yShift))
            p.addCurve(to: CGPoint(x: 51.0, y: 44.6 + yShift), control1: CGPoint(x: 57.8, y: 49.4 + yShift), control2: CGPoint(x: 54.8, y: 46.0 + yShift))
            p.closeSubpath()
            p.move(to: CGPoint(x: 69.0, y: 44.6 + yShift))
            p.addCurve(to: CGPoint(x: 73.2, y: 56.6 + yShift), control1: CGPoint(x: 73.6, y: 47.0 + yShift), control2: CGPoint(x: 75.6, y: 52.2 + yShift))
            p.addQuadCurve(to: CGPoint(x: 61.0, y: 54.2 + yShift), control: CGPoint(x: 67.0, y: 59.0 + yShift))
            p.addCurve(to: CGPoint(x: 69.0, y: 44.6 + yShift), control1: CGPoint(x: 62.2, y: 49.4 + yShift), control2: CGPoint(x: 65.2, y: 46.0 + yShift))
            p.closeSubpath()
        }
        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 50.4, y: 35.2 + yShift)); p.addLine(to: CGPoint(x: 51.0, y: 44.6 + yShift))
                p.move(to: CGPoint(x: 69.6, y: 35.2 + yShift)); p.addLine(to: CGPoint(x: 69.0, y: 44.6 + yShift))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            cups.fill(darkFill.opacity(0.92))
            cups.fill(pink.opacity(0.34))
            cups.stroke(pink, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 46.8, y: 56.6 + yShift))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: 56.4 + yShift), control: CGPoint(x: 53.2, y: 59.2 + yShift))
                p.addQuadCurve(to: CGPoint(x: 73.2, y: 56.6 + yShift), control: CGPoint(x: 66.8, y: 59.2 + yShift))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.85, lineCap: .round))
            Circle().fill(darkFill).overlay(Circle().stroke(pink, lineWidth: 1.35))
                .frame(width: 2.8, height: 2.8).position(x: 60, y: 55.2 + yShift)
        }
    }

    private func cheekBlushView(y: CGFloat = 26.4, opacity: Double = 0.85) -> some View {
        ZStack {
            Ellipse().fill(pink.opacity(0.62)).frame(width: 4.2, height: 2.3).position(x: 57.0, y: y)
            Ellipse().fill(pink.opacity(0.62)).frame(width: 4.2, height: 2.3).position(x: 63.0, y: y)
        }
        .opacity(opacity)
    }

    private func lowerLegView(isLeft: Bool, kneeY: CGFloat, footY: CGFloat, rearHeel: Bool = false) -> some View {
        let outX: CGFloat = isLeft ? 45.6 : 74.4
        let outFootX: CGFloat = isLeft ? 48.4 : 71.6
        let inX: CGFloat = isLeft ? 55.2 : 64.8
        let inFootX: CGFloat = isLeft ? 53.8 : 66.2
        let shoeX: CGFloat = isLeft ? 50.8 : 69.2
        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: outX, y: kneeY))
                p.addCurve(to: CGPoint(x: outFootX, y: footY), control1: CGPoint(x: isLeft ? 44.6 : 75.4, y: (kneeY + footY) * 0.45), control2: CGPoint(x: isLeft ? 46.2 : 73.8, y: (kneeY + footY) * 0.72))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: inX, y: kneeY))
                p.addCurve(to: CGPoint(x: inFootX, y: footY), control1: CGPoint(x: isLeft ? 56.2 : 63.8, y: (kneeY + footY) * 0.45), control2: CGPoint(x: isLeft ? 55.2 : 64.8, y: (kneeY + footY) * 0.72))
            }
            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            if rearHeel {
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(Color.white, lineWidth: 1.45))
                    .overlay(Rectangle().fill(pink).frame(height: 1.2).padding(.horizontal, 1.2), alignment: .bottom)
                    .frame(width: 6.8, height: 5.4).position(x: shoeX, y: footY + 2.6)
            } else {
                Capsule().fill(darkFill).overlay(Capsule().stroke(Color.white, lineWidth: 1.45))
                    .frame(width: 7.4, height: 5.2).position(x: shoeX, y: footY + 2.8)
            }
        }
    }

    private func elevatorScene(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 3.6)) / 3.6
        let openP = smooth01(0.06, 0.18, c) * (1.0 - smooth01(0.82, 0.93, c))
        let ya = evaluateYank(cycle: c, start: 0.22)
        let doorShift = CGFloat(openP) * 42.0
        let squirm = CGFloat(sin(c * .pi * 6.0)) * ya.afterEnv
        let flash1 = (c > 0.32 && c < 0.44) ? sin(((c - 0.32) / 0.12) * .pi) : ((c > 0.58 && c < 0.70) ? sin(((c - 0.58) / 0.12) * .pi) : 0.0)
        let flash2 = (c > 0.44 && c < 0.56) ? sin(((c - 0.44) / 0.12) * .pi) : 0.0

        return ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 18.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.white.opacity(0.34), lineWidth: 1.5))
                .frame(width: 100, height: 148).position(x: 60, y: 88)
            RoundedRectangle(cornerRadius: 2.5)
                .fill(Color(red: 20.0 / 255.0, green: 20.0 / 255.0, blue: 28.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(Color.white.opacity(0.36), lineWidth: 1.1))
                .frame(width: 32, height: 9).position(x: 60, y: 7.5)
            Path { p in
                p.move(to: CGPoint(x: 51, y: 9)); p.addLine(to: CGPoint(x: 54, y: 5.5)); p.addLine(to: CGPoint(x: 57, y: 9))
            }
            .stroke(pink.opacity(0.35 + 0.65 * openP), style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
            Circle().fill(pink.opacity(0.35 + 0.65 * openP)).frame(width: 2.8, height: 2.8).position(x: 64, y: 7.5)

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 14, y: 148)); p.addLine(to: CGPoint(x: 28, y: 140)); p.addLine(to: CGPoint(x: 92, y: 140)); p.addLine(to: CGPoint(x: 106, y: 148))
                    p.move(to: CGPoint(x: 28, y: 24)); p.addLine(to: CGPoint(x: 28, y: 140))
                    p.move(to: CGPoint(x: 92, y: 24)); p.addLine(to: CGPoint(x: 92, y: 140))
                    p.move(to: CGPoint(x: 28, y: 96)); p.addLine(to: CGPoint(x: 92, y: 96))
                }
                .stroke(Color.white.opacity(0.26), lineWidth: 1.1)
                Path { p in p.move(to: CGPoint(x: 42, y: 20)); p.addLine(to: CGPoint(x: 78, y: 20)) }
                    .stroke(pink.opacity(0.45), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

                yankStreaksView(ya)

                ZStack {
                    elevatorFigureSilhouette
                    cheekBlushView(y: 26.4, opacity: ya.blushOpacity)
                    let hBraJiggle = -abs(sway) * 1.5 * ya.afterEnv + ya.startleJump * 0.65
                skimpyBraView(yShift: 0)
                    .scaleEffect(x: 1.0 - hBraJiggle * 0.025, y: 1.0 + hBraJiggle * 0.034, anchor: UnitPoint(x: 0.5, y: 50.0 / 164.0))
                    .offset(x: -sway * 0.85, y: hBraJiggle)
                    elevatorCuffs
                    pantsAndHandsView(ya, sway: squirm, yShift: 0, poolYShift: 0, isRear: false)
                }
                .offset(x: squirm * 1.5, y: ya.startleJump - abs(squirm) * 0.5)
                .rotationEffect(.degrees(Double(squirm) * 2.8), anchor: UnitPoint(x: 0.5, y: 148.0 / 164.0))

                Rectangle().fill(Color(red: 21.0 / 255.0, green: 21.0 / 255.0, blue: 29.0 / 255.0))
                    .overlay(Rectangle().stroke(Color.white.opacity(0.42), lineWidth: 1.3))
                    .overlay(Rectangle().fill(pink.opacity(0.65)).frame(width: 1.4), alignment: .trailing)
                    .frame(width: 46, height: 144).position(x: 37 - doorShift, y: 88)
                Rectangle().fill(Color(red: 21.0 / 255.0, green: 21.0 / 255.0, blue: 29.0 / 255.0))
                    .overlay(Rectangle().stroke(Color.white.opacity(0.42), lineWidth: 1.3))
                    .overlay(Rectangle().fill(pink.opacity(0.65)).frame(width: 1.4), alignment: .leading)
                    .frame(width: 46, height: 144).position(x: 83 + doorShift, y: 88)
            }
            .frame(width: 120, height: 164)
            .mask(RoundedRectangle(cornerRadius: 3).frame(width: 92, height: 144).position(x: 60, y: 88))

            Image(systemName: "sparkle").font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                .position(x: 16, y: 26).scaleEffect(0.35 + 0.8 * flash1).opacity(flash1)
            Image(systemName: "sparkle").font(.system(size: 12, weight: .bold)).foregroundStyle(pink)
                .position(x: 104, y: 36).scaleEffect(0.35 + 0.8 * flash2).opacity(flash2)
        }
    }

    private var elevatorFigureSilhouette: some View {
        ZStack {
            Path { p in
                p.move(to: CGPoint(x: 60, y: 15.6))
                p.addCurve(to: CGPoint(x: 49.8, y: 27.6), control1: CGPoint(x: 51.6, y: 15.6), control2: CGPoint(x: 49.4, y: 20.6))
                p.addCurve(to: CGPoint(x: 44.8, y: 49.2), control1: CGPoint(x: 49.0, y: 34.8), control2: CGPoint(x: 46.8, y: 41.6))
                p.move(to: CGPoint(x: 60, y: 15.6))
                p.addCurve(to: CGPoint(x: 70.2, y: 27.6), control1: CGPoint(x: 68.4, y: 15.6), control2: CGPoint(x: 70.6, y: 20.6))
                p.addCurve(to: CGPoint(x: 75.2, y: 49.2), control1: CGPoint(x: 71.0, y: 34.8), control2: CGPoint(x: 73.2, y: 41.6))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
            Ellipse().fill(darkFill.opacity(0.72)).overlay(Ellipse().stroke(Color.white, lineWidth: 1.9))
                .frame(width: 10.8, height: 14.0).position(x: 60, y: 25.0)
            Path { p in
                p.move(to: CGPoint(x: 57.2, y: 31.6))
                p.addCurve(to: CGPoint(x: 47.0, y: 36.2), control1: CGPoint(x: 55.2, y: 34.4), control2: CGPoint(x: 51.6, y: 35.6))
                p.addCurve(to: CGPoint(x: 41.6, y: 54.6), control1: CGPoint(x: 43.2, y: 41.8), control2: CGPoint(x: 40.8, y: 48.8))
                p.addCurve(to: CGPoint(x: 50.2, y: 65.8), control1: CGPoint(x: 42.4, y: 59.4), control2: CGPoint(x: 45.8, y: 63.2))
                p.move(to: CGPoint(x: 47.0, y: 43.2))
                p.addCurve(to: CGPoint(x: 50.4, y: 67.5), control1: CGPoint(x: 47.8, y: 51.6), control2: CGPoint(x: 50.6, y: 60.2))
                p.addCurve(to: CGPoint(x: 38.0, y: 87.0), control1: CGPoint(x: 45.2, y: 73.6), control2: CGPoint(x: 38.0, y: 79.4))
                p.addCurve(to: CGPoint(x: 46.4, y: 118.2), control1: CGPoint(x: 38.0, y: 97.6), control2: CGPoint(x: 42.2, y: 108.4))
                p.addCurve(to: CGPoint(x: 48.6, y: 152.2), control1: CGPoint(x: 45.4, y: 129.6), control2: CGPoint(x: 46.8, y: 141.0))
                p.move(to: CGPoint(x: 62.8, y: 31.6))
                p.addCurve(to: CGPoint(x: 73.0, y: 36.2), control1: CGPoint(x: 64.8, y: 34.4), control2: CGPoint(x: 68.4, y: 35.6))
                p.addCurve(to: CGPoint(x: 78.4, y: 54.6), control1: CGPoint(x: 76.8, y: 41.8), control2: CGPoint(x: 79.2, y: 48.8))
                p.addCurve(to: CGPoint(x: 69.8, y: 65.8), control1: CGPoint(x: 77.6, y: 59.4), control2: CGPoint(x: 74.2, y: 63.2))
                p.move(to: CGPoint(x: 73.0, y: 43.2))
                p.addCurve(to: CGPoint(x: 69.6, y: 67.5), control1: CGPoint(x: 72.2, y: 51.6), control2: CGPoint(x: 69.4, y: 60.2))
                p.addCurve(to: CGPoint(x: 82.0, y: 87.0), control1: CGPoint(x: 74.8, y: 73.6), control2: CGPoint(x: 82.0, y: 79.4))
                p.addCurve(to: CGPoint(x: 73.6, y: 118.2), control1: CGPoint(x: 82.0, y: 97.6), control2: CGPoint(x: 77.8, y: 108.4))
                p.addCurve(to: CGPoint(x: 71.4, y: 152.2), control1: CGPoint(x: 74.6, y: 129.6), control2: CGPoint(x: 73.2, y: 141.0))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            Circle().fill(Color.white).frame(width: 2.3, height: 2.3).position(x: 60, y: 71.2)
            Path { p in
                p.move(to: CGPoint(x: 50.5, y: 79.2)); p.addCurve(to: CGPoint(x: 58.2, y: 91.0), control1: CGPoint(x: 53.4, y: 83.4), control2: CGPoint(x: 55.8, y: 87.2))
                p.move(to: CGPoint(x: 69.5, y: 79.2)); p.addCurve(to: CGPoint(x: 61.8, y: 91.0), control1: CGPoint(x: 66.6, y: 83.4), control2: CGPoint(x: 64.2, y: 87.2))
                p.move(to: CGPoint(x: 58.2, y: 91.0)); p.addQuadCurve(to: CGPoint(x: 61.8, y: 91.0), control: CGPoint(x: 60, y: 92.7))
                p.move(to: CGPoint(x: 58.2, y: 91.0)); p.addCurve(to: CGPoint(x: 53.8, y: 152.2), control1: CGPoint(x: 56.2, y: 112), control2: CGPoint(x: 55.6, y: 134))
                p.move(to: CGPoint(x: 61.8, y: 91.0)); p.addCurve(to: CGPoint(x: 66.2, y: 152.2), control1: CGPoint(x: 63.8, y: 112), control2: CGPoint(x: 64.4, y: 134))
            }
            .stroke(Color(white: 0.84), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            Capsule().fill(darkFill).overlay(Capsule().stroke(Color.white, lineWidth: 1.45)).frame(width: 7.4, height: 5.2).position(x: 50.8, y: 155.0)
            Capsule().fill(darkFill).overlay(Capsule().stroke(Color.white, lineWidth: 1.45)).frame(width: 7.4, height: 5.2).position(x: 69.2, y: 155.0)
        }
        .compositingGroup().opacity(0.54)
    }

    private var elevatorCuffs: some View {
        let cuffs = Path { p in
            p.move(to: CGPoint(x: 46.0, y: 62.6)); p.addLine(to: CGPoint(x: 49.2, y: 60.0))
            p.addLine(to: CGPoint(x: 50.1, y: 62.1)); p.addLine(to: CGPoint(x: 47.2, y: 64.5)); p.closeSubpath()
            p.move(to: CGPoint(x: 74.0, y: 62.6)); p.addLine(to: CGPoint(x: 70.8, y: 60.0))
            p.addLine(to: CGPoint(x: 69.9, y: 62.1)); p.addLine(to: CGPoint(x: 72.8, y: 64.5)); p.closeSubpath()
        }
        return ZStack {
            cuffs.fill(darkFill)
            cuffs.stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            Circle().fill(darkFill).overlay(Circle().stroke(pink, lineWidth: 1.35)).frame(width: 2.9, height: 2.9).position(x: 45.6, y: 63.4)
            Circle().fill(darkFill).overlay(Circle().stroke(pink, lineWidth: 1.35)).frame(width: 2.9, height: 2.9).position(x: 74.4, y: 63.4)
        }
    }

    private func fittedPantsPath(isRear: Bool) -> Path {
        if isRear {
            return Path { p in
                p.move(to: CGPoint(x: 44.0, y: 72.8))
                p.addQuadCurve(to: CGPoint(x: 76.0, y: 72.8), control: CGPoint(x: 60.0, y: 76.6))
                p.addCurve(to: CGPoint(x: 83.7, y: 87.6), control1: CGPoint(x: 80.8, y: 76.8), control2: CGPoint(x: 83.7, y: 82.0))
                p.addCurve(to: CGPoint(x: 75.5, y: 114.2), control1: CGPoint(x: 83.7, y: 97.6), control2: CGPoint(x: 79.6, y: 106.4))
                p.addCurve(to: CGPoint(x: 73.1, y: 140.5), control1: CGPoint(x: 76.4, y: 123.6), control2: CGPoint(x: 74.8, y: 132.4))
                p.addQuadCurve(to: CGPoint(x: 64.2, y: 140.5), control: CGPoint(x: 68.6, y: 142.0))
                p.addCurve(to: CGPoint(x: 63.9, y: 114.2), control1: CGPoint(x: 65.4, y: 132.4), control2: CGPoint(x: 64.8, y: 123.6))
                p.addCurve(to: CGPoint(x: 61.2, y: 94.2), control1: CGPoint(x: 63.7, y: 108.4), control2: CGPoint(x: 62.8, y: 101.8))
                p.addQuadCurve(to: CGPoint(x: 58.8, y: 94.2), control: CGPoint(x: 60.0, y: 93.4))
                p.addCurve(to: CGPoint(x: 56.1, y: 114.2), control1: CGPoint(x: 57.2, y: 101.8), control2: CGPoint(x: 56.3, y: 108.4))
                p.addCurve(to: CGPoint(x: 55.8, y: 140.5), control1: CGPoint(x: 55.2, y: 123.6), control2: CGPoint(x: 54.6, y: 132.4))
                p.addQuadCurve(to: CGPoint(x: 46.9, y: 140.5), control: CGPoint(x: 51.4, y: 142.0))
                p.addCurve(to: CGPoint(x: 44.5, y: 114.2), control1: CGPoint(x: 45.2, y: 132.4), control2: CGPoint(x: 43.6, y: 123.6))
                p.addCurve(to: CGPoint(x: 36.3, y: 87.6), control1: CGPoint(x: 40.4, y: 106.4), control2: CGPoint(x: 36.3, y: 97.6))
                p.addCurve(to: CGPoint(x: 44.0, y: 72.8), control1: CGPoint(x: 36.3, y: 82.0), control2: CGPoint(x: 39.2, y: 76.8))
                p.closeSubpath()
            }
        } else {
            return Path { p in
                p.move(to: CGPoint(x: 44.2, y: 73.6))
                p.addQuadCurve(to: CGPoint(x: 75.8, y: 73.6), control: CGPoint(x: 60.0, y: 77.6))
                p.addCurve(to: CGPoint(x: 82.9, y: 87.0), control1: CGPoint(x: 80.2, y: 77.6), control2: CGPoint(x: 82.9, y: 82.0))
                p.addCurve(to: CGPoint(x: 75.3, y: 115.0), control1: CGPoint(x: 82.9, y: 97.0), control2: CGPoint(x: 79.4, y: 106.4))
                p.addCurve(to: CGPoint(x: 73.2, y: 144.5), control1: CGPoint(x: 76.2, y: 125.0), control2: CGPoint(x: 74.8, y: 135.2))
                p.addQuadCurve(to: CGPoint(x: 64.4, y: 144.5), control: CGPoint(x: 68.8, y: 146.0))
                p.addCurve(to: CGPoint(x: 63.9, y: 115.0), control1: CGPoint(x: 65.4, y: 135.2), control2: CGPoint(x: 64.8, y: 125.0))
                p.addCurve(to: CGPoint(x: 61.2, y: 92.2), control1: CGPoint(x: 63.7, y: 108.4), control2: CGPoint(x: 62.8, y: 100.4))
                p.addQuadCurve(to: CGPoint(x: 58.8, y: 92.2), control: CGPoint(x: 60.0, y: 93.4))
                p.addCurve(to: CGPoint(x: 56.1, y: 115.0), control1: CGPoint(x: 57.2, y: 100.4), control2: CGPoint(x: 56.3, y: 108.4))
                p.addCurve(to: CGPoint(x: 55.6, y: 144.5), control1: CGPoint(x: 55.2, y: 125.0), control2: CGPoint(x: 54.6, y: 135.2))
                p.addQuadCurve(to: CGPoint(x: 46.8, y: 144.5), control: CGPoint(x: 51.2, y: 146.0))
                p.addCurve(to: CGPoint(x: 44.7, y: 115.0), control1: CGPoint(x: 45.2, y: 135.2), control2: CGPoint(x: 43.8, y: 125.0))
                p.addCurve(to: CGPoint(x: 37.1, y: 87.0), control1: CGPoint(x: 40.6, y: 106.4), control2: CGPoint(x: 37.1, y: 97.0))
                p.addCurve(to: CGPoint(x: 44.2, y: 73.6), control1: CGPoint(x: 37.1, y: 82.0), control2: CGPoint(x: 39.8, y: 77.6))
                p.closeSubpath()
            }
        }
    }

    private func snugPooledPantsView(yTop: CGFloat, showButton: Bool) -> some View {
        let body = Path { p in
            p.move(to: CGPoint(x: 46.0, y: yTop))
            p.addQuadCurve(to: CGPoint(x: 74.0, y: yTop), control: CGPoint(x: 60.0, y: yTop + 3.9))
            p.addCurve(to: CGPoint(x: 74.8, y: yTop + 14.3), control1: CGPoint(x: 76.2, y: yTop + 3.6), control2: CGPoint(x: 76.6, y: yTop + 9.0))
            p.addQuadCurve(to: CGPoint(x: 60.0, y: yTop + 14.7), control: CGPoint(x: 67.4, y: yTop + 16.8))
            p.addQuadCurve(to: CGPoint(x: 45.2, y: yTop + 14.3), control: CGPoint(x: 52.6, y: yTop + 16.8))
            p.addCurve(to: CGPoint(x: 46.0, y: yTop), control1: CGPoint(x: 43.4, y: yTop + 9.0), control2: CGPoint(x: 43.8, y: yTop + 3.6))
            p.closeSubpath()
        }
        return ZStack {
            body.fill(darkFill.opacity(0.95))
            body.fill(pink.opacity(0.36))
            body.stroke(pink, style: StrokeStyle(lineWidth: 2.05, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 46.4, y: yTop + 2.6))
                p.addQuadCurve(to: CGPoint(x: 73.6, y: yTop + 2.6), control: CGPoint(x: 60.0, y: yTop + 6.4))
            }
            .stroke(Color.white.opacity(0.82), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 45.4, y: yTop + 7.2))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: yTop + 7.4), control: CGPoint(x: 52.8, y: yTop + 9.6))
                p.addQuadCurve(to: CGPoint(x: 74.6, y: yTop + 7.2), control: CGPoint(x: 67.2, y: yTop + 9.6))
                p.move(to: CGPoint(x: 45.8, y: yTop + 11.5))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: yTop + 11.7), control: CGPoint(x: 52.8, y: yTop + 13.7))
                p.addQuadCurve(to: CGPoint(x: 74.2, y: yTop + 11.5), control: CGPoint(x: 67.2, y: yTop + 13.7))
            }
            .stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            if showButton {
                Circle().fill(Color.white).frame(width: 2.7, height: 2.7).position(x: 60, y: yTop + 4.6)
            }
        }
    }

    private func lerpPt(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
        let u = CGFloat(min(1.0, max(0.0, t)))
        return CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u)
    }

    private func evalArmKey(_ keys: [(Double, CGPoint)], at c: Double) -> CGPoint {
        guard let first = keys.first else { return .zero }
        if c <= first.0 { return first.1 }
        for i in 0..<(keys.count - 1) {
            let k0 = keys[i]
            let k1 = keys[i + 1]
            if c >= k0.0 && c <= k1.0 {
                let u = smooth01(k0.0, k1.0, c)
                return lerpPt(k0.1, k1.1, u)
            }
        }
        return keys.last?.1 ?? .zero
    }

    private func sculptedArmView(isLeft: Bool, shoulder: CGPoint, elbow: CGPoint, wrist: CGPoint, palm: CGPoint, handUp: Double) -> some View {
        let sign: CGFloat = isLeft ? 1.0 : -1.0
        func perp(_ a: CGPoint, _ b: CGPoint, _ halfW: CGFloat) -> CGPoint {
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = max(0.001, hypot(dx, dy))
            return CGPoint(x: (-dy / len) * halfW, y: (dx / len) * halfW)
        }
        let uN = perp(shoulder, elbow, 2.35 * sign)
        let fN = perp(elbow, wrist, 1.95 * sign)
        let wN = perp(elbow, wrist, 1.45 * sign)
        let hLen = max(0.001, hypot(palm.x - wrist.x, palm.y - wrist.y))
        let hDirX = (palm.x - wrist.x) / hLen
        let hDirY = (palm.y - wrist.y) / hLen
        let tip1 = CGPoint(x: palm.x + hDirX * 3.8 - hDirY * 1.6 * sign, y: palm.y + hDirY * 3.8 + hDirX * 1.6 * sign)
        let tip2 = CGPoint(x: palm.x + hDirX * 4.4, y: palm.y + hDirY * 4.4)
        let tip3 = CGPoint(x: palm.x + hDirX * 3.5 + hDirY * 1.6 * sign, y: palm.y + hDirY * 3.5 - hDirX * 1.6 * sign)
        let thumb = CGPoint(x: wrist.x + hDirX * 2.2 + hDirY * 2.9 * sign, y: wrist.y + hDirY * 2.2 - hDirX * 2.9 * sign)

        let upperTube = Path { p in
            p.move(to: CGPoint(x: shoulder.x + uN.x, y: shoulder.y + uN.y))
            p.addLine(to: CGPoint(x: elbow.x + uN.x * 0.86, y: elbow.y + uN.y * 0.86))
            p.addLine(to: CGPoint(x: elbow.x - uN.x * 0.86, y: elbow.y - uN.y * 0.86))
            p.addLine(to: CGPoint(x: shoulder.x - uN.x, y: shoulder.y - uN.y))
            p.closeSubpath()
        }
        let foreTube = Path { p in
            p.move(to: CGPoint(x: elbow.x + fN.x, y: elbow.y + fN.y))
            p.addLine(to: CGPoint(x: wrist.x + wN.x, y: wrist.y + wN.y))
            p.addLine(to: CGPoint(x: wrist.x - wN.x, y: wrist.y - wN.y))
            p.addLine(to: CGPoint(x: elbow.x - fN.x, y: elbow.y - fN.y))
            p.closeSubpath()
        }
        return ZStack {
            upperTube.fill(darkFill.opacity(0.86))
            foreTube.fill(darkFill.opacity(0.86))
            Path { p in
                p.move(to: CGPoint(x: shoulder.x + uN.x, y: shoulder.y + uN.y))
                p.addLine(to: CGPoint(x: elbow.x + uN.x * 0.86, y: elbow.y + uN.y * 0.86))
                p.move(to: CGPoint(x: shoulder.x - uN.x, y: shoulder.y - uN.y))
                p.addLine(to: CGPoint(x: elbow.x - uN.x * 0.86, y: elbow.y - uN.y * 0.86))
                p.move(to: CGPoint(x: elbow.x + fN.x, y: elbow.y + fN.y))
                p.addLine(to: CGPoint(x: wrist.x + wN.x, y: wrist.y + wN.y))
                p.move(to: CGPoint(x: elbow.x - fN.x, y: elbow.y - fN.y))
                p.addLine(to: CGPoint(x: wrist.x - wN.x, y: wrist.y - wN.y))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))
            Circle().fill(darkFill.opacity(0.92)).overlay(Circle().stroke(Color.white, lineWidth: 1.65))
                .frame(width: 4.8, height: 4.8).position(palm)
            Path { p in
                if handUp > 0.35 {
                    p.move(to: palm); p.addLine(to: tip1)
                    p.move(to: palm); p.addLine(to: tip2)
                    p.move(to: palm); p.addLine(to: tip3)
                    p.move(to: wrist); p.addLine(to: thumb)
                } else {
                    p.move(to: CGPoint(x: palm.x - 1.4, y: palm.y + 0.6)); p.addLine(to: CGPoint(x: palm.x + 1.4, y: palm.y + 0.6))
                }
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
        }
    }
    private func fullBleedGymBackdrop(t: Double) -> some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 16.0 / 255.0),
                    Color(red: 16.0 / 255.0, green: 14.0 / 255.0, blue: 21.0 / 255.0),
                    Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 14.0 / 255.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            Path { p in
                for ry in [18.0, 42.0, 68.0] {
                    p.move(to: CGPoint(x: 0, y: ry)); p.addLine(to: CGPoint(x: 320, y: ry))
                }
                for rx in [40.0, 92.0, 160.0, 228.0, 280.0] {
                    p.move(to: CGPoint(x: rx, y: 0)); p.addLine(to: CGPoint(x: rx, y: 74))
                }
            }
            .stroke(Color.white.opacity(0.12), lineWidth: 1.0)

            ForEach(0..<2, id: \.self) { i in
                let ly: CGFloat = i == 0 ? 22.0 : 48.0
                let lw: CGFloat = i == 0 ? 126.0 : 94.0
                Capsule()
                    .fill(pink.opacity(0.24))
                    .overlay(Capsule().stroke(pink.opacity(0.75), lineWidth: 1.25))
                    .frame(width: lw, height: 4.2)
                    .position(x: 160, y: ly)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 2.5)
                    .fill(Color(red: 15.0 / 255.0, green: 12.0 / 255.0, blue: 19.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(pink.opacity(0.82), lineWidth: 1.2))
                    .frame(width: 58, height: 13)
                Text("CARDIO")
                    .font(.system(size: 6.8, weight: .black, design: .rounded))
                    .tracking(1.4)
                    .foregroundStyle(pink)
            }
            .position(x: 160, y: 74)

            Path { p in
                p.move(to: CGPoint(x: 0, y: 84)); p.addLine(to: CGPoint(x: 320, y: 84))
                p.move(to: CGPoint(x: 0, y: 216)); p.addLine(to: CGPoint(x: 320, y: 216))
                for mx in [64.0, 128.0, 192.0, 256.0] {
                    p.move(to: CGPoint(x: mx, y: 84)); p.addLine(to: CGPoint(x: mx, y: 216))
                }
                for sx in [22.0, 96.0, 214.0, 282.0] {
                    p.move(to: CGPoint(x: sx, y: 120)); p.addLine(to: CGPoint(x: sx + 18, y: 94))
                    p.move(to: CGPoint(x: sx + 8, y: 124)); p.addLine(to: CGPoint(x: sx + 22, y: 104))
                }
            }
            .stroke(Color.white.opacity(0.16), style: StrokeStyle(lineWidth: 1.0, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 18, y: 122)); p.addLine(to: CGPoint(x: 78, y: 122))
                p.addLine(to: CGPoint(x: 84, y: 216)); p.move(to: CGPoint(x: 18, y: 122)); p.addLine(to: CGPoint(x: 12, y: 216))
                p.move(to: CGPoint(x: 12, y: 216)); p.addLine(to: CGPoint(x: 84, y: 216))
                p.addLine(to: CGPoint(x: 92, y: 240)); p.addLine(to: CGPoint(x: 4, y: 240)); p.closeSubpath()
                p.move(to: CGPoint(x: 242, y: 122)); p.addLine(to: CGPoint(x: 302, y: 122))
                p.addLine(to: CGPoint(x: 308, y: 216)); p.move(to: CGPoint(x: 242, y: 122)); p.addLine(to: CGPoint(x: 236, y: 216))
                p.move(to: CGPoint(x: 236, y: 216)); p.addLine(to: CGPoint(x: 308, y: 216))
                p.addLine(to: CGPoint(x: 316, y: 240)); p.addLine(to: CGPoint(x: 228, y: 240)); p.closeSubpath()
            }
            .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))

            Rectangle()
                .fill(Color(red: 12.0 / 255.0, green: 12.0 / 255.0, blue: 16.0 / 255.0))
                .frame(width: 320, height: 104)
                .position(x: 160, y: 268)
            Path { p in
                for (x1, x2) in [(84.0, 10.0), (124.0, 82.0), (160.0, 160.0), (196.0, 238.0), (236.0, 310.0)] {
                    p.move(to: CGPoint(x: x1, y: 216)); p.addLine(to: CGPoint(x: x2, y: 320))
                }
                for fy in [242.0, 268.0, 296.0] {
                    p.move(to: CGPoint(x: 0, y: fy)); p.addLine(to: CGPoint(x: 320, y: fy))
                }
            }
            .stroke(Color.white.opacity(0.16), lineWidth: 1.0)

            RoundedRectangle(cornerRadius: 1.5)
                .fill(pink.opacity(0.32))
                .overlay(RoundedRectangle(cornerRadius: 1.5).stroke(pink.opacity(0.85), lineWidth: 1.1))
                .frame(width: 5.5, height: 12.0)
                .rotationEffect(.degrees(74))
                .position(x: 108, y: 248)
        }
    }

    private func watcherPerson(cx: CGFloat, headY: CGFloat, s: CGFloat, baseY: CGFloat = 322, fill: Color, capDir: CGFloat = 0, ponytailDir: CGFloat = 0, hoodie: Bool = false, bun: Bool = false) -> some View {
        let body = Path { p in
            p.move(to: CGPoint(x: cx - 15.0 * s, y: baseY))
            p.addCurve(to: CGPoint(x: cx - 3.5 * s, y: headY + 8.4 * s), control1: CGPoint(x: cx - 13.8 * s, y: headY + 11.2 * s), control2: CGPoint(x: cx - 8.8 * s, y: headY + 9.0 * s))
            p.addLine(to: CGPoint(x: cx - 3.5 * s, y: headY + 5.6 * s))
            p.addCurve(to: CGPoint(x: cx, y: headY - 6.0 * s), control1: CGPoint(x: cx - 6.6 * s, y: headY + 3.0 * s), control2: CGPoint(x: cx - 6.2 * s, y: headY - 5.4 * s))
            p.addCurve(to: CGPoint(x: cx + 3.5 * s, y: headY + 5.6 * s), control1: CGPoint(x: cx + 6.2 * s, y: headY - 5.4 * s), control2: CGPoint(x: cx + 6.6 * s, y: headY + 3.0 * s))
            p.addLine(to: CGPoint(x: cx + 3.5 * s, y: headY + 8.4 * s))
            p.addCurve(to: CGPoint(x: cx + 15.0 * s, y: baseY), control1: CGPoint(x: cx + 8.8 * s, y: headY + 9.0 * s), control2: CGPoint(x: cx + 13.8 * s, y: headY + 11.2 * s))
            p.closeSubpath()
        }
        return ZStack {
            body.fill(fill)
            body.stroke(Color.white.opacity(0.60), style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: cx - 4.8 * s, y: headY - 3.0 * s))
                p.addQuadCurve(to: CGPoint(x: cx + 4.8 * s, y: headY - 3.0 * s), control: CGPoint(x: cx, y: headY - 6.5 * s))
            }.stroke(pink.opacity(0.46), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
            if capDir != 0 {
                Path { p in
                    p.move(to: CGPoint(x: cx + capDir * 3.5 * s, y: headY - 3.0 * s))
                    p.addLine(to: CGPoint(x: cx + capDir * 9.8 * s, y: headY - 1.2 * s))
                    p.addLine(to: CGPoint(x: cx + capDir * 3.8 * s, y: headY + 0.3 * s))
                }.stroke(pink.opacity(0.76), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
            }
            if ponytailDir != 0 {
                Path { p in
                    p.move(to: CGPoint(x: cx + ponytailDir * 4.8 * s, y: headY - 0.8 * s))
                    p.addQuadCurve(to: CGPoint(x: cx + ponytailDir * 7.6 * s, y: headY + 7.8 * s), control: CGPoint(x: cx + ponytailDir * 9.6 * s, y: headY + 2.2 * s))
                }.stroke(Color.white.opacity(0.54), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
            }
            if hoodie {
                Path { p in
                    p.move(to: CGPoint(x: cx - 7.2 * s, y: headY + 9.2 * s))
                    p.addQuadCurve(to: CGPoint(x: cx + 7.2 * s, y: headY + 9.2 * s), control: CGPoint(x: cx, y: headY + 14.0 * s))
                }.stroke(pink.opacity(0.50), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            }
            if bun {
                Circle().fill(fill).overlay(Circle().stroke(Color.white.opacity(0.56), lineWidth: 1.15))
                    .frame(width: 4.6 * s, height: 4.6 * s).position(x: cx, y: headY - 7.4 * s)
            }
        }
    }

    private func watcherPhone(x: CGFloat, y: CGFloat, tilt: Double, recOn: Bool, w: CGFloat = 6.2, h: CGFloat = 10.2, landscape: Bool = false) -> some View {
        let pw = landscape ? h : w
        let ph = landscape ? w : h
        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: x - pw * 0.42, y: y - ph * 0.42))
                p.addLine(to: CGPoint(x: x + pw * 0.42, y: y - ph * 0.42))
                p.addLine(to: CGPoint(x: x + pw * 1.15, y: y - ph * 1.85))
                p.addLine(to: CGPoint(x: x - pw * 1.15, y: y - ph * 1.85))
                p.closeSubpath()
            }
            .fill(pink.opacity(0.11))
            ZStack {
                RoundedRectangle(cornerRadius: 1.15).fill(Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 19.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 1.15).fill(pink.opacity(0.50)))
                    .overlay(RoundedRectangle(cornerRadius: 1.15).stroke(pink, lineWidth: 1.2))
                    .frame(width: pw, height: ph)
                Circle().fill(Color.white.opacity(recOn ? 0.95 : 0.25))
                    .frame(width: 1.9, height: 1.9).offset(x: pw * 0.24, y: -ph * 0.24)
            }
            .rotationEffect(.degrees(tilt))
            .position(x: x, y: y)
        }
    }

    private func gymMidgroundWatchers(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 3.6)) / 3.6
        let lEnv = CGFloat(smooth01(0.20, 0.25, c) * (1.0 - smooth01(0.90, 0.94, c)))
        let bobL = CGFloat(-abs(sin(t * 14.0))) * 3.2 * lEnv
        let bobR = CGFloat(-abs(sin(t * 13.2 + 1.2))) * 3.2 * lEnv
        let recOn = sin(t * 7.0) > 0
        let f = Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 20.0 / 255.0)
        return ZStack {
            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.25)).frame(width: 9.6, height: 9.6).position(x: 100, y: 140)
                Path { p in p.move(to: CGPoint(x: 95.5, y: 137)); p.addQuadCurve(to: CGPoint(x: 104.5, y: 137), control: CGPoint(x: 100, y: 133.5)) }.stroke(pink, lineWidth: 1.2)
                Path { p in
                    p.move(to: CGPoint(x: 92, y: 148)); p.addQuadCurve(to: CGPoint(x: 108, y: 148), control: CGPoint(x: 100, y: 144.5))
                    p.addLine(to: CGPoint(x: 110, y: 184)); p.addLine(to: CGPoint(x: 107, y: 224)); p.addLine(to: CGPoint(x: 102, y: 224))
                    p.addLine(to: CGPoint(x: 100, y: 192)); p.addLine(to: CGPoint(x: 97, y: 224)); p.addLine(to: CGPoint(x: 92, y: 224))
                    p.addLine(to: CGPoint(x: 90, y: 184)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 92, y: 148)); p.addQuadCurve(to: CGPoint(x: 108, y: 148), control: CGPoint(x: 100, y: 144.5))
                        p.addLine(to: CGPoint(x: 110, y: 184)); p.addLine(to: CGPoint(x: 107, y: 224)); p.move(to: CGPoint(x: 92, y: 148)); p.addLine(to: CGPoint(x: 90, y: 184)); p.addLine(to: CGPoint(x: 92, y: 224))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.2)
                )
                Path { p in
                    p.move(to: CGPoint(x: 92, y: 151)); p.addLine(to: CGPoint(x: 86, y: 164)); p.addLine(to: CGPoint(x: 91, y: 170))
                    p.move(to: CGPoint(x: 108, y: 151)); p.addLine(to: CGPoint(x: 114, y: 156)); p.addLine(to: CGPoint(x: 118, y: 148))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 119.5, y: 145.5, tilt: 14, recOn: recOn, w: 4.2, h: 6.8)
            }
            .opacity(0.78).offset(y: bobL)

            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.25)).frame(width: 9.6, height: 9.6).position(x: 220, y: 142)
                Path { p in p.move(to: CGPoint(x: 217, y: 139)); p.addLine(to: CGPoint(x: 211, y: 140)); p.addLine(to: CGPoint(x: 217, y: 142)) }.stroke(pink, lineWidth: 1.2)
                Path { p in
                    p.move(to: CGPoint(x: 212, y: 150)); p.addQuadCurve(to: CGPoint(x: 228, y: 150), control: CGPoint(x: 220, y: 146.5))
                    p.addLine(to: CGPoint(x: 230, y: 186)); p.addLine(to: CGPoint(x: 227, y: 224)); p.addLine(to: CGPoint(x: 222, y: 224))
                    p.addLine(to: CGPoint(x: 220, y: 194)); p.addLine(to: CGPoint(x: 217, y: 224)); p.addLine(to: CGPoint(x: 212, y: 224))
                    p.addLine(to: CGPoint(x: 210, y: 186)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 212, y: 150)); p.addQuadCurve(to: CGPoint(x: 228, y: 150), control: CGPoint(x: 220, y: 146.5))
                        p.addLine(to: CGPoint(x: 230, y: 186)); p.addLine(to: CGPoint(x: 227, y: 224)); p.move(to: CGPoint(x: 212, y: 150)); p.addLine(to: CGPoint(x: 210, y: 186)); p.addLine(to: CGPoint(x: 212, y: 224))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.2)
                )
                Path { p in
                    p.move(to: CGPoint(x: 212, y: 153)); p.addLine(to: CGPoint(x: 206, y: 158)); p.addLine(to: CGPoint(x: 202, y: 150))
                    p.move(to: CGPoint(x: 228, y: 153)); p.addLine(to: CGPoint(x: 233, y: 171)); p.addLine(to: CGPoint(x: 229, y: 180))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 225, y: 180)); p.addLine(to: CGPoint(x: 234, y: 180))
                    p.move(to: CGPoint(x: 226, y: 177.5)); p.addLine(to: CGPoint(x: 226, y: 182.5))
                    p.move(to: CGPoint(x: 233, y: 177.5)); p.addLine(to: CGPoint(x: 233, y: 182.5))
                }.stroke(pink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                watcherPhone(x: 200.5, y: 147.5, tilt: -14, recOn: recOn, w: 4.2, h: 6.8)
            }
            .opacity(0.78).offset(y: bobR)
        }
    }
    private func fullBleedGymForeground(t: Double) -> some View {
        let bobL = CGFloat(-abs(sin(t * 11.5))) * 2.2
        let bobR = CGFloat(-abs(sin(t * 11.0 + 1.1))) * 2.3
        let recOn = sin(t * 7.0) > 0
        let ha1 = (t.truncatingRemainder(dividingBy: 1.35)) / 1.35
        let ha2 = ((t + 0.68).truncatingRemainder(dividingBy: 1.35)) / 1.35
        let f1p = (t.truncatingRemainder(dividingBy: 1.6)) / 1.6
        let f1 = (f1p > 0.14 && f1p < 0.34) ? sin(((f1p - 0.14) / 0.20) * .pi) : 0.0
        let fgFill = Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 17.0 / 255.0)

        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 76, y: 306)); p.addLine(to: CGPoint(x: 244, y: 306))
                p.move(to: CGPoint(x: 88, y: 306)); p.addLine(to: CGPoint(x: 84, y: 322))
                p.move(to: CGPoint(x: 232, y: 306)); p.addLine(to: CGPoint(x: 236, y: 322))
            }.stroke(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            RoundedRectangle(cornerRadius: 2.5).fill(Color(red: 18.0 / 255.0, green: 17.0 / 255.0, blue: 26.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 2.5).stroke(pink.opacity(0.45), lineWidth: 1.2))
                .frame(width: 136, height: 7).position(x: 160, y: 302.5)

            ZStack {
                watcherPerson(cx: 106, headY: 275, s: 1.30, fill: fgFill, capDir: 1)
                Path { p in p.move(to: CGPoint(x: 97, y: 271)); p.addCurve(to: CGPoint(x: 115, y: 271), control1: CGPoint(x: 97, y: 263), control2: CGPoint(x: 115, y: 263)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 98, y: 286)); p.addLine(to: CGPoint(x: 101, y: 304))
                    p.move(to: CGPoint(x: 114, y: 286)); p.addLine(to: CGPoint(x: 111, y: 304))
                }.stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                Path { p in p.move(to: CGPoint(x: 119, y: 294)); p.addLine(to: CGPoint(x: 128, y: 280)); p.addLine(to: CGPoint(x: 135, y: 266)) }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 136.5, y: 261.0, tilt: 12, recOn: recOn, w: 6.2, h: 10.2)
            }
            .offset(y: bobL)

            ZStack {
                watcherPerson(cx: 202, headY: 276, s: 1.28, fill: fgFill, ponytailDir: 1)
                Path { p in
                    p.move(to: CGPoint(x: 188, y: 296)); p.addLine(to: CGPoint(x: 185, y: 280)); p.addLine(to: CGPoint(x: 187, y: 268))
                    p.move(to: CGPoint(x: 216, y: 296)); p.addLine(to: CGPoint(x: 211, y: 280)); p.addLine(to: CGPoint(x: 203, y: 268))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 193.5, y: 263.5, tilt: -8, recOn: recOn, w: 6.4, h: 10.4, landscape: true)
                RoundedRectangle(cornerRadius: 1.6).fill(Color(red: 18.0 / 255.0, green: 17.0 / 255.0, blue: 26.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(pink, lineWidth: 1.15))
                    .frame(width: 7.2, height: 12.0).position(x: 157.6, y: 293.0)
            }
            .offset(y: bobR)

            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 116, y: 256 - CGFloat(ha1 * 13.0)).opacity(sin(ha1 * .pi))
            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 214, y: 260 - CGFloat(ha2 * 13.0)).opacity(sin(ha2 * .pi))
            Image(systemName: "sparkle").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .position(x: 136, y: 258).scaleEffect(0.3 + 0.85 * f1).opacity(f1)
        }
    }

    private func loungeMidgroundWatchers(t: Double) -> some View {
        let bobL = CGFloat(-abs(sin(t * 10.5))) * 1.8
        let bobR = CGFloat(-abs(sin(t * 10.0 + 1.2))) * 1.8
        let recOn = sin(t * 7.0) > 0
        let f = Color(red: 18.0 / 255.0, green: 12.0 / 255.0, blue: 24.0 / 255.0)
        return ZStack {
            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.2)).frame(width: 9.2, height: 9.2).position(x: 99, y: 154)
                Path { p in
                    p.move(to: CGPoint(x: 91, y: 162)); p.addQuadCurve(to: CGPoint(x: 107, y: 162), control: CGPoint(x: 99, y: 158))
                    p.addLine(to: CGPoint(x: 109, y: 194)); p.addLine(to: CGPoint(x: 89, y: 194)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 91, y: 162)); p.addQuadCurve(to: CGPoint(x: 107, y: 162), control: CGPoint(x: 99, y: 158))
                        p.addLine(to: CGPoint(x: 109, y: 194)); p.move(to: CGPoint(x: 91, y: 162)); p.addLine(to: CGPoint(x: 89, y: 194))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.2)
                )
                Path { p in p.move(to: CGPoint(x: 106, y: 166)); p.addLine(to: CGPoint(x: 113, y: 168)); p.addLine(to: CGPoint(x: 118, y: 159)) }
                    .stroke(Color.white.opacity(0.76), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                Path { p in p.move(to: CGPoint(x: 88, y: 188)); p.addLine(to: CGPoint(x: 116, y: 188)); p.move(to: CGPoint(x: 102, y: 188)); p.addLine(to: CGPoint(x: 102, y: 222)) }
                    .stroke(Color.white.opacity(0.42), style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
                Path { p in p.move(to: CGPoint(x: 93, y: 179)); p.addLine(to: CGPoint(x: 101, y: 179)); p.addLine(to: CGPoint(x: 97, y: 184)); p.closeSubpath(); p.move(to: CGPoint(x: 97, y: 184)); p.addLine(to: CGPoint(x: 97, y: 188)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 119.0, y: 156.5, tilt: 14, recOn: recOn, w: 4.0, h: 6.6)
            }
            .opacity(0.80).offset(y: bobL)

            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.2)).frame(width: 9.2, height: 9.2).position(x: 221, y: 154)
                Path { p in p.move(to: CGPoint(x: 225, y: 153)); p.addQuadCurve(to: CGPoint(x: 228, y: 163), control: CGPoint(x: 230, y: 156)) }
                    .stroke(Color.white.opacity(0.52), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 213, y: 162)); p.addQuadCurve(to: CGPoint(x: 229, y: 162), control: CGPoint(x: 221, y: 158))
                    p.addLine(to: CGPoint(x: 231, y: 194)); p.addLine(to: CGPoint(x: 211, y: 194)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 213, y: 162)); p.addQuadCurve(to: CGPoint(x: 229, y: 162), control: CGPoint(x: 221, y: 158))
                        p.addLine(to: CGPoint(x: 231, y: 194)); p.move(to: CGPoint(x: 213, y: 162)); p.addLine(to: CGPoint(x: 211, y: 194))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.2)
                )
                Path { p in p.move(to: CGPoint(x: 214, y: 166)); p.addLine(to: CGPoint(x: 207, y: 168)); p.addLine(to: CGPoint(x: 202, y: 159)) }
                    .stroke(Color.white.opacity(0.76), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                Path { p in p.move(to: CGPoint(x: 204, y: 188)); p.addLine(to: CGPoint(x: 232, y: 188)); p.move(to: CGPoint(x: 218, y: 188)); p.addLine(to: CGPoint(x: 218, y: 222)) }
                    .stroke(Color.white.opacity(0.42), style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
                Path { p in p.move(to: CGPoint(x: 219, y: 179)); p.addLine(to: CGPoint(x: 227, y: 179)); p.addLine(to: CGPoint(x: 223, y: 184)); p.closeSubpath(); p.move(to: CGPoint(x: 223, y: 184)); p.addLine(to: CGPoint(x: 223, y: 188)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 201.0, y: 156.5, tilt: -14, recOn: recOn, w: 4.0, h: 6.6)
            }
            .opacity(0.80).offset(y: bobR)
        }
    }

    private func fullBleedLoungeForeground(t: Double) -> some View {
        let bobL = CGFloat(-abs(sin(t * 11.5))) * 2.2
        let bobR = CGFloat(-abs(sin(t * 11.0 + 1.1))) * 2.3
        let recOn = sin(t * 7.0) > 0
        let ha1 = (t.truncatingRemainder(dividingBy: 1.35)) / 1.35
        let ha2 = ((t + 0.68).truncatingRemainder(dividingBy: 1.35)) / 1.35
        let f1p = (t.truncatingRemainder(dividingBy: 1.6)) / 1.6
        let f1 = (f1p > 0.14 && f1p < 0.34) ? sin(((f1p - 0.14) / 0.20) * .pi) : 0.0
        let fgFill = Color(red: 13.0 / 255.0, green: 10.0 / 255.0, blue: 20.0 / 255.0)
        return ZStack {
            Rectangle().fill(Color(red: 16.0 / 255.0, green: 11.0 / 255.0, blue: 21.0 / 255.0))
                .overlay(Rectangle().stroke(Color.white.opacity(0.26), lineWidth: 1.1))
                .frame(width: 164, height: 19).position(x: 160, y: 312.5)
            Path { p in p.move(to: CGPoint(x: 76, y: 303)); p.addLine(to: CGPoint(x: 244, y: 303)) }
                .stroke(pink.opacity(0.72), style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 150, y: 291)); p.addLine(to: CGPoint(x: 159, y: 291)); p.addLine(to: CGPoint(x: 154.5, y: 297)); p.closeSubpath()
                p.move(to: CGPoint(x: 154.5, y: 297)); p.addLine(to: CGPoint(x: 154.5, y: 303))
                p.move(to: CGPoint(x: 164, y: 293)); p.addLine(to: CGPoint(x: 171, y: 293)); p.addLine(to: CGPoint(x: 167.5, y: 298)); p.closeSubpath()
                p.move(to: CGPoint(x: 167.5, y: 298)); p.addLine(to: CGPoint(x: 167.5, y: 303))
            }.stroke(pink, style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))

            ZStack {
                watcherPerson(cx: 98, headY: 274, s: 1.32, fill: fgFill, hoodie: true)
                watcherPerson(cx: 136, headY: 278, s: 1.26, fill: fgFill, ponytailDir: -1)
                Path { p in
                    p.move(to: CGPoint(x: 111, y: 296)); p.addLine(to: CGPoint(x: 120, y: 282)); p.addLine(to: CGPoint(x: 127, y: 271))
                    p.move(to: CGPoint(x: 122, y: 299)); p.addLine(to: CGPoint(x: 123, y: 283)); p.addLine(to: CGPoint(x: 126, y: 271))
                }.stroke(Color.white.opacity(0.72), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 126.0, y: 266.0, tilt: 12, recOn: recOn, w: 6.4, h: 10.4)
            }
            .offset(y: bobL)
            ZStack {
                watcherPerson(cx: 184, headY: 278, s: 1.26, fill: fgFill, bun: true)
                watcherPerson(cx: 222, headY: 274, s: 1.32, fill: fgFill, capDir: -1)
                Path { p in
                    p.move(to: CGPoint(x: 170, y: 299)); p.addLine(to: CGPoint(x: 177, y: 283)); p.addLine(to: CGPoint(x: 184, y: 270))
                    p.move(to: CGPoint(x: 201, y: 299)); p.addLine(to: CGPoint(x: 197, y: 283)); p.addLine(to: CGPoint(x: 194, y: 270))
                }.stroke(Color.white.opacity(0.72), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 190.0, y: 265.0, tilt: -10, recOn: recOn, w: 6.6, h: 10.6, landscape: true)
            }
            .offset(y: bobR)
            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 110, y: 260 - CGFloat(ha1 * 13.0)).opacity(sin(ha1 * .pi))
            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 210, y: 264 - CGFloat(ha2 * 13.0)).opacity(sin(ha2 * .pi))
            Image(systemName: "sparkle").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .position(x: 126, y: 262).scaleEffect(0.3 + 0.85 * f1).opacity(f1)
        }
    }
    private func marketMidgroundWatchers(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 3.6)) / 3.6
        let lEnv = CGFloat(smooth01(0.20, 0.25, c) * (1.0 - smooth01(0.90, 0.94, c)))
        let bobL = CGFloat(-abs(sin(t * 14.0))) * 3.2 * lEnv
        let bobR = CGFloat(-abs(sin(t * 13.2 + 1.2))) * 3.2 * lEnv
        let recOn = sin(t * 7.0) > 0
        let f = Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 20.0 / 255.0)
        return ZStack {
            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.70), lineWidth: 1.25)).frame(width: 9.6, height: 9.6).position(x: 100, y: 144)
                Path { p in
                    p.move(to: CGPoint(x: 91, y: 153)); p.addQuadCurve(to: CGPoint(x: 108, y: 153), control: CGPoint(x: 100, y: 149))
                    p.addLine(to: CGPoint(x: 110, y: 188)); p.addLine(to: CGPoint(x: 108, y: 228)); p.addLine(to: CGPoint(x: 102, y: 228))
                    p.addLine(to: CGPoint(x: 100, y: 196)); p.addLine(to: CGPoint(x: 96, y: 228)); p.addLine(to: CGPoint(x: 90, y: 228))
                    p.addLine(to: CGPoint(x: 88, y: 188)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 91, y: 153)); p.addQuadCurve(to: CGPoint(x: 108, y: 153), control: CGPoint(x: 100, y: 149))
                        p.addLine(to: CGPoint(x: 110, y: 188)); p.addLine(to: CGPoint(x: 108, y: 228)); p.move(to: CGPoint(x: 91, y: 153)); p.addLine(to: CGPoint(x: 88, y: 188)); p.addLine(to: CGPoint(x: 90, y: 228))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.25)
                )
                RoundedRectangle(cornerRadius: 1.6).fill(pink.opacity(0.22)).overlay(RoundedRectangle(cornerRadius: 1.6).stroke(pink, lineWidth: 1.1))
                    .frame(width: 13, height: 9.5).position(x: 92.5, y: 186.8)
                Path { p in p.move(to: CGPoint(x: 107, y: 157)); p.addLine(to: CGPoint(x: 113, y: 163)); p.addLine(to: CGPoint(x: 117, y: 154)) }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 118.0, y: 151.0, tilt: 14, recOn: recOn, w: 4.2, h: 6.8)
            }
            .opacity(0.78).offset(y: bobL)

            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.70), lineWidth: 1.25)).frame(width: 9.6, height: 9.6).position(x: 220, y: 144)
                Path { p in p.move(to: CGPoint(x: 217, y: 141)); p.addLine(to: CGPoint(x: 210, y: 142)); p.addLine(to: CGPoint(x: 217, y: 144)) }.stroke(pink, lineWidth: 1.2)
                Path { p in
                    p.move(to: CGPoint(x: 212, y: 153)); p.addQuadCurve(to: CGPoint(x: 229, y: 153), control: CGPoint(x: 220, y: 149))
                    p.addLine(to: CGPoint(x: 231, y: 188)); p.addLine(to: CGPoint(x: 229, y: 228)); p.addLine(to: CGPoint(x: 223, y: 228))
                    p.addLine(to: CGPoint(x: 220, y: 196)); p.addLine(to: CGPoint(x: 216, y: 228)); p.addLine(to: CGPoint(x: 210, y: 228))
                    p.addLine(to: CGPoint(x: 208, y: 188)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 212, y: 153)); p.addQuadCurve(to: CGPoint(x: 229, y: 153), control: CGPoint(x: 220, y: 149))
                        p.addLine(to: CGPoint(x: 231, y: 188)); p.addLine(to: CGPoint(x: 229, y: 228)); p.move(to: CGPoint(x: 212, y: 153)); p.addLine(to: CGPoint(x: 208, y: 188)); p.addLine(to: CGPoint(x: 210, y: 228))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.25)
                )
                Rectangle().fill(pink.opacity(0.20)).overlay(Rectangle().stroke(pink.opacity(0.68), lineWidth: 0.95))
                    .frame(width: 13, height: 30).position(x: 220, y: 177)
                Path { p in p.move(to: CGPoint(x: 213, y: 156)); p.addLine(to: CGPoint(x: 206, y: 161)); p.addLine(to: CGPoint(x: 202, y: 153)) }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 201.5, y: 150.5, tilt: -14, recOn: recOn, w: 4.2, h: 6.8)
            }
            .opacity(0.78).offset(y: bobR)
        }
    }
    private func fullBleedMarketForeground(t: Double) -> some View {
        let bobL = CGFloat(-abs(sin(t * 11.5))) * 2.2
        let bobR = CGFloat(-abs(sin(t * 11.0 + 1.1))) * 2.3
        let recOn = sin(t * 7.0) > 0
        let ha1 = (t.truncatingRemainder(dividingBy: 1.35)) / 1.35
        let ha2 = ((t + 0.68).truncatingRemainder(dividingBy: 1.35)) / 1.35
        let f1p = (t.truncatingRemainder(dividingBy: 1.6)) / 1.6
        let f1 = (f1p > 0.14 && f1p < 0.34) ? sin(((f1p - 0.14) / 0.20) * .pi) : 0.0
        let fgFill = Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 17.0 / 255.0)

        return ZStack {
            ZStack {
                watcherPerson(cx: 108, headY: 275, s: 1.28, fill: fgFill, hoodie: true)
                Path { p in p.move(to: CGPoint(x: 119, y: 294)); p.addLine(to: CGPoint(x: 126, y: 280)); p.addLine(to: CGPoint(x: 132, y: 266)) }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 133.0, y: 261.0, tilt: 12, recOn: recOn, w: 6.2, h: 10.0)
                Path { p in
                    p.move(to: CGPoint(x: 76, y: 299)); p.addLine(to: CGPoint(x: 152, y: 299))
                    p.addLine(to: CGPoint(x: 146, y: 322)); p.addLine(to: CGPoint(x: 82, y: 322)); p.closeSubpath()
                }.fill(Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 20.0 / 255.0).opacity(0.88))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 76, y: 299)); p.addLine(to: CGPoint(x: 152, y: 299))
                        p.addLine(to: CGPoint(x: 146, y: 322)); p.move(to: CGPoint(x: 76, y: 299)); p.addLine(to: CGPoint(x: 82, y: 322))
                        p.move(to: CGPoint(x: 96, y: 299)); p.addLine(to: CGPoint(x: 98, y: 322))
                        p.move(to: CGPoint(x: 114, y: 299)); p.addLine(to: CGPoint(x: 114, y: 322))
                        p.move(to: CGPoint(x: 132, y: 299)); p.addLine(to: CGPoint(x: 130, y: 322))
                        p.move(to: CGPoint(x: 80, y: 310)); p.addLine(to: CGPoint(x: 148, y: 310))
                    }.stroke(Color.white.opacity(0.32), lineWidth: 1.1)
                )
                Path { p in p.move(to: CGPoint(x: 74, y: 299)); p.addLine(to: CGPoint(x: 154, y: 299)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineCap: .round))
            }
            .offset(y: bobL)

            ZStack {
                watcherPerson(cx: 204, headY: 276, s: 1.28, fill: fgFill, bun: true)
                Path { p in
                    p.move(to: CGPoint(x: 190, y: 296)); p.addLine(to: CGPoint(x: 186, y: 280)); p.addLine(to: CGPoint(x: 189, y: 267))
                    p.move(to: CGPoint(x: 217, y: 296)); p.addLine(to: CGPoint(x: 213, y: 280)); p.addLine(to: CGPoint(x: 204, y: 268))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 194.5, y: 263.0, tilt: -9, recOn: recOn, w: 6.2, h: 10.2, landscape: true)
                Path { p in
                    p.move(to: CGPoint(x: 214, y: 301)); p.addLine(to: CGPoint(x: 234, y: 301))
                    p.addLine(to: CGPoint(x: 236, y: 322)); p.addLine(to: CGPoint(x: 212, y: 322)); p.closeSubpath()
                }.fill(Color(red: 18.0 / 255.0, green: 16.0 / 255.0, blue: 26.0 / 255.0))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 214, y: 301)); p.addLine(to: CGPoint(x: 234, y: 301))
                        p.move(to: CGPoint(x: 219, y: 301)); p.addQuadCurve(to: CGPoint(x: 229, y: 301), control: CGPoint(x: 224, y: 293))
                    }.stroke(pink.opacity(0.65), lineWidth: 1.2)
                )
            }
            .offset(y: bobR)

            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 116, y: 256 - CGFloat(ha1 * 13.0)).opacity(sin(ha1 * .pi))
            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 214, y: 260 - CGFloat(ha2 * 13.0)).opacity(sin(ha2 * .pi))
            Image(systemName: "sparkle").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .position(x: 133, y: 258).scaleEffect(0.3 + 0.85 * f1).opacity(f1)
        }
    }

    private func cityBlockMidgroundWatchers(t: Double) -> some View {
        let bobL = CGFloat(-abs(sin(t * 10.5))) * 1.8
        let bobR = CGFloat(-abs(sin(t * 10.0 + 1.2))) * 1.8
        let recOn = sin(t * 7.0) > 0
        let f = Color(red: 13.0 / 255.0, green: 11.0 / 255.0, blue: 21.0 / 255.0)
        return ZStack {
            Group {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.1)).frame(width: 7.2, height: 7.2).position(x: 44, y: 96)
                RoundedRectangle(cornerRadius: 0.7).fill(pink.opacity(0.52)).overlay(RoundedRectangle(cornerRadius: 0.7).stroke(pink, lineWidth: 0.95))
                    .frame(width: 3.2, height: 5.2).rotationEffect(.degrees(24)).position(x: 52.6, y: 101.6)
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.1)).frame(width: 7.2, height: 7.2).position(x: 276, y: 96)
                RoundedRectangle(cornerRadius: 0.7).fill(pink.opacity(0.52)).overlay(RoundedRectangle(cornerRadius: 0.7).stroke(pink, lineWidth: 0.95))
                    .frame(width: 3.2, height: 5.2).rotationEffect(.degrees(-24)).position(x: 267.4, y: 101.6)
            }
            .opacity(0.80)

            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.2)).frame(width: 9.2, height: 9.2).position(x: 96, y: 174)
                Path { p in
                    p.move(to: CGPoint(x: 88, y: 182)); p.addQuadCurve(to: CGPoint(x: 104, y: 182), control: CGPoint(x: 96, y: 178))
                    p.addLine(to: CGPoint(x: 106, y: 210)); p.addLine(to: CGPoint(x: 104, y: 238)); p.addLine(to: CGPoint(x: 99, y: 238))
                    p.addLine(to: CGPoint(x: 96, y: 214)); p.addLine(to: CGPoint(x: 93, y: 238)); p.addLine(to: CGPoint(x: 88, y: 238))
                    p.addLine(to: CGPoint(x: 86, y: 210)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 88, y: 182)); p.addQuadCurve(to: CGPoint(x: 104, y: 182), control: CGPoint(x: 96, y: 178))
                        p.addLine(to: CGPoint(x: 106, y: 210)); p.addLine(to: CGPoint(x: 104, y: 238)); p.move(to: CGPoint(x: 88, y: 182)); p.addLine(to: CGPoint(x: 86, y: 210)); p.addLine(to: CGPoint(x: 88, y: 238))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.2)
                )
                Path { p in p.move(to: CGPoint(x: 103, y: 185)); p.addLine(to: CGPoint(x: 109, y: 188)); p.addLine(to: CGPoint(x: 113, y: 179)) }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 114.0, y: 176.5, tilt: 14, recOn: recOn, w: 4.0, h: 6.6)
            }
            .opacity(0.80).offset(y: bobL)

            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.72), lineWidth: 1.2)).frame(width: 9.2, height: 9.2).position(x: 224, y: 176)
                Path { p in
                    p.move(to: CGPoint(x: 216, y: 184)); p.addQuadCurve(to: CGPoint(x: 232, y: 184), control: CGPoint(x: 224, y: 180))
                    p.addLine(to: CGPoint(x: 234, y: 210)); p.addLine(to: CGPoint(x: 232, y: 238)); p.addLine(to: CGPoint(x: 227, y: 238))
                    p.addLine(to: CGPoint(x: 224, y: 214)); p.addLine(to: CGPoint(x: 221, y: 238)); p.addLine(to: CGPoint(x: 216, y: 238))
                    p.addLine(to: CGPoint(x: 214, y: 210)); p.closeSubpath()
                }.fill(f).overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 216, y: 184)); p.addQuadCurve(to: CGPoint(x: 232, y: 184), control: CGPoint(x: 224, y: 180))
                        p.addLine(to: CGPoint(x: 234, y: 210)); p.addLine(to: CGPoint(x: 232, y: 238)); p.move(to: CGPoint(x: 216, y: 184)); p.addLine(to: CGPoint(x: 214, y: 210)); p.addLine(to: CGPoint(x: 216, y: 238))
                    }.stroke(Color.white.opacity(0.64), lineWidth: 1.2)
                )
                Path { p in p.move(to: CGPoint(x: 217, y: 187)); p.addLine(to: CGPoint(x: 211, y: 190)); p.addLine(to: CGPoint(x: 207, y: 181)) }
                    .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 206.0, y: 178.5, tilt: -14, recOn: recOn, w: 4.0, h: 6.6)
            }
            .opacity(0.80).offset(y: bobR)
        }
    }
    private func fullBleedCityBlockForeground(t: Double) -> some View {
        let bobL = CGFloat(-abs(sin(t * 11.5))) * 2.2
        let bobR = CGFloat(-abs(sin(t * 11.0 + 1.1))) * 2.3
        let recOn = sin(t * 7.0) > 0
        let ha1 = (t.truncatingRemainder(dividingBy: 1.35)) / 1.35
        let ha2 = ((t + 0.68).truncatingRemainder(dividingBy: 1.35)) / 1.35
        let f1p = (t.truncatingRemainder(dividingBy: 1.6)) / 1.6
        let f1 = (f1p > 0.14 && f1p < 0.34) ? sin(((f1p - 0.14) / 0.20) * .pi) : 0.0
        let fgFill = Color(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 16.0 / 255.0)

        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 62, y: 322)); p.addLine(to: CGPoint(x: 72, y: 302)); p.addLine(to: CGPoint(x: 144, y: 302)); p.addLine(to: CGPoint(x: 154, y: 322)); p.closeSubpath()
                p.move(to: CGPoint(x: 188, y: 322)); p.addLine(to: CGPoint(x: 198, y: 304)); p.addLine(to: CGPoint(x: 264, y: 304)); p.addLine(to: CGPoint(x: 274, y: 322)); p.closeSubpath()
            }.fill(Color(red: 11.0 / 255.0, green: 10.0 / 255.0, blue: 18.0 / 255.0))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 62, y: 322)); p.addLine(to: CGPoint(x: 72, y: 302)); p.addLine(to: CGPoint(x: 144, y: 302)); p.addLine(to: CGPoint(x: 154, y: 322))
                    p.move(to: CGPoint(x: 188, y: 322)); p.addLine(to: CGPoint(x: 198, y: 304)); p.addLine(to: CGPoint(x: 264, y: 304)); p.addLine(to: CGPoint(x: 274, y: 322))
                }.stroke(Color.white.opacity(0.34), lineWidth: 1.3)
            )
            RoundedRectangle(cornerRadius: 1.2).fill(pink.opacity(0.68)).frame(width: 12, height: 4.2).position(x: 80, y: 309)
            RoundedRectangle(cornerRadius: 1.2).fill(pink.opacity(0.68)).frame(width: 12, height: 4.2).position(x: 254, y: 310)

            ZStack {
                watcherPerson(cx: 96, headY: 274, s: 1.28, fill: fgFill, hoodie: true)
                watcherPerson(cx: 131, headY: 278, s: 1.24, fill: fgFill, capDir: 1)
                Path { p in
                    p.move(to: CGPoint(x: 111, y: 294)); p.addLine(to: CGPoint(x: 120, y: 278)); p.addLine(to: CGPoint(x: 127, y: 264))
                    p.move(to: CGPoint(x: 124, y: 298)); p.addLine(to: CGPoint(x: 125, y: 282)); p.addLine(to: CGPoint(x: 128, y: 269))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 129.0, y: 262.0, tilt: 12, recOn: recOn, w: 6.2, h: 10.2)
            }
            .offset(y: bobL)

            ZStack {
                watcherPerson(cx: 189, headY: 278, s: 1.24, fill: fgFill, ponytailDir: -1)
                watcherPerson(cx: 224, headY: 274, s: 1.28, fill: fgFill, capDir: -1)
                Path { p in
                    p.move(to: CGPoint(x: 175, y: 298)); p.addLine(to: CGPoint(x: 181, y: 282)); p.addLine(to: CGPoint(x: 187, y: 269))
                    p.move(to: CGPoint(x: 204, y: 298)); p.addLine(to: CGPoint(x: 200, y: 282)); p.addLine(to: CGPoint(x: 196, y: 269))
                    p.move(to: CGPoint(x: 210, y: 295)); p.addLine(to: CGPoint(x: 202, y: 282)); p.addLine(to: CGPoint(x: 198, y: 274))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 192.0, y: 264.0, tilt: -8, recOn: recOn, w: 6.4, h: 10.4, landscape: true)
            }
            .offset(y: bobR)

            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 110, y: 256 - CGFloat(ha1 * 13.0)).opacity(sin(ha1 * .pi))
            Text("HA").font(.system(size: 7.8, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 212, y: 258 - CGFloat(ha2 * 13.0)).opacity(sin(ha2 * .pi))
            Image(systemName: "sparkle").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .position(x: 129, y: 258).scaleEffect(0.3 + 0.85 * f1).opacity(f1)
        }
    }
    private func treadmillScene(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 3.6)) / 3.6
        let ya = evaluateYank(cycle: c, start: 0.13)
        let stepPhase = (t / 0.6) * .pi * 2.0
        let sway = CGFloat(cos(stepPhase))
        let leftLift = max(0, sway) * ya.afterEnv
        let rightLift = max(0, -sway) * ya.afterEnv
        let jiggleL = CGFloat(sin(stepPhase - 0.55)) * ya.afterEnv
        let jiggleR = CGFloat(sin(stepPhase + .pi - 0.55)) * ya.afterEnv
        let snapBounce = CGFloat((c > 0.17 && c < 0.27) ? sin(((c - 0.17) / 0.10) * .pi * 2.0) * 2.2 : 0.0)
        let cheekLY = -jiggleL * 2.3 + snapBounce
        let cheekRY = -jiggleR * 2.3 + snapBounce
        let cheekLSX = CGFloat(1.0) - jiggleL * 0.065
        let cheekLSY = CGFloat(1.0) + jiggleL * 0.075
        let cheekRSX = CGFloat(1.0) - jiggleR * 0.065
        let cheekRSY = CGFloat(1.0) + jiggleR * 0.075
        let rearLeggings = fittedPantsPath(isRear: true)
        let handL = Path { p in
            p.move(to: CGPoint(x: 39.5, y: 71.2))
            p.addCurve(to: CGPoint(x: 49.4, y: 72.6), control1: CGPoint(x: 42.2, y: 69.2), control2: CGPoint(x: 47.4, y: 69.8))
            p.addLine(to: CGPoint(x: 49.6, y: 78.8))
            p.addCurve(to: CGPoint(x: 39.6, y: 78.2), control1: CGPoint(x: 47.2, y: 80.8), control2: CGPoint(x: 42.2, y: 80.8))
            p.closeSubpath()
        }
        let handR = Path { p in
            p.move(to: CGPoint(x: 80.5, y: 71.2))
            p.addCurve(to: CGPoint(x: 70.6, y: 72.6), control1: CGPoint(x: 77.8, y: 69.2), control2: CGPoint(x: 72.6, y: 69.8))
            p.addLine(to: CGPoint(x: 70.4, y: 78.8))
            p.addCurve(to: CGPoint(x: 80.4, y: 78.2), control1: CGPoint(x: 72.8, y: 80.8), control2: CGPoint(x: 77.8, y: 80.8))
            p.closeSubpath()
        }

        return ZStack {
            RoundedRectangle(cornerRadius: 3).fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 26.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 3).stroke(Color.white.opacity(0.34), lineWidth: 1.25))
                .frame(width: 52, height: 16).position(x: 60, y: 50)
            RoundedRectangle(cornerRadius: 1.6).fill(Color(red: 12.0 / 255.0, green: 12.0 / 255.0, blue: 18.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(pink.opacity(0.65), lineWidth: 1.05))
                .frame(width: 32, height: 9).position(x: 60, y: 50)
            Path { p in
                p.move(to: CGPoint(x: 49, y: 52)); p.addLine(to: CGPoint(x: 49, y: 49))
                p.move(to: CGPoint(x: 54, y: 52)); p.addLine(to: CGPoint(x: 54, y: 47.5))
                p.move(to: CGPoint(x: 59, y: 52)); p.addLine(to: CGPoint(x: 59, y: 48.5))
                p.move(to: CGPoint(x: 64, y: 52)); p.addLine(to: CGPoint(x: 64, y: 47))
                p.move(to: CGPoint(x: 69, y: 52)); p.addLine(to: CGPoint(x: 69, y: 49.5))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 34, y: 52)); p.addLine(to: CGPoint(x: 24, y: 68)); p.addLine(to: CGPoint(x: 26, y: 154))
                p.move(to: CGPoint(x: 86, y: 52)); p.addLine(to: CGPoint(x: 96, y: 68)); p.addLine(to: CGPoint(x: 94, y: 154))
            }
            .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 24, y: 68)); p.addLine(to: CGPoint(x: 36, y: 60))
                p.move(to: CGPoint(x: 96, y: 68)); p.addLine(to: CGPoint(x: 84, y: 60))
            }
            .stroke(pink.opacity(0.78), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 28, y: 136)); p.addLine(to: CGPoint(x: 92, y: 136))
                p.addLine(to: CGPoint(x: 106, y: 160)); p.addLine(to: CGPoint(x: 14, y: 160)); p.closeSubpath()
            }
            .fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 24.0 / 255.0))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 28, y: 136)); p.addLine(to: CGPoint(x: 92, y: 136))
                    p.addLine(to: CGPoint(x: 106, y: 160)); p.addLine(to: CGPoint(x: 14, y: 160)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.45), lineWidth: 1.45)
            )
            ForEach(0..<3, id: \.self) { idx in
                let p = ((t / 0.72) + Double(idx) / 3.0).truncatingRemainder(dividingBy: 1.0)
                let y = CGFloat(138.0 + p * 21.0)
                let hw = CGFloat(24.0 + p * 17.0)
                let op = min(1.0, p * 4.0) * min(1.0, (1.0 - p) * 4.0) * 0.72
                Path { path in path.move(to: CGPoint(x: 60 - hw, y: y)); path.addLine(to: CGPoint(x: 60 + hw, y: y)) }
                    .stroke(idx == 1 ? Color.white.opacity(op * 0.7) : pink.opacity(op), lineWidth: 1.3)
            }

            yankStreaksView(ya)

            ZStack {
                ZStack {
                    Ellipse().fill(darkFill).overlay(Ellipse().stroke(Color.white, lineWidth: 1.9))
                        .frame(width: 10.8, height: 14.0).position(x: 60, y: 23.6)
                    Path { p in
                        p.move(to: CGPoint(x: 57.0, y: 30.4))
                        p.addCurve(to: CGPoint(x: 46.2, y: 35.8), control1: CGPoint(x: 54.8, y: 33.4), control2: CGPoint(x: 51.0, y: 34.8))
                        p.addCurve(to: CGPoint(x: 31.8, y: 62.6), control1: CGPoint(x: 40.4, y: 42.4), control2: CGPoint(x: 35.6, y: 52.8))
                        p.addCurve(to: CGPoint(x: 35.4, y: 64.0), control1: CGPoint(x: 30.8, y: 64.8), control2: CGPoint(x: 33.8, y: 66.4))
                        p.addCurve(to: CGPoint(x: 46.8, y: 43.2), control1: CGPoint(x: 39.0, y: 56.6), control2: CGPoint(x: 42.8, y: 49.0))
                        p.addCurve(to: CGPoint(x: 50.2, y: 67.2), control1: CGPoint(x: 47.8, y: 51.4), control2: CGPoint(x: 50.6, y: 59.8))
                        p.addCurve(to: CGPoint(x: 37.2, y: 87.6), control1: CGPoint(x: 44.6, y: 73.0), control2: CGPoint(x: 37.2, y: 79.4))
                        p.addCurve(to: CGPoint(x: 45.4, y: 114.2), control1: CGPoint(x: 37.2, y: 97.6), control2: CGPoint(x: 41.2, y: 106.4))

                        p.move(to: CGPoint(x: 63.0, y: 30.4))
                        p.addCurve(to: CGPoint(x: 73.8, y: 35.8), control1: CGPoint(x: 65.2, y: 33.4), control2: CGPoint(x: 69.0, y: 34.8))
                        p.addCurve(to: CGPoint(x: 88.2, y: 62.6), control1: CGPoint(x: 79.6, y: 42.4), control2: CGPoint(x: 84.4, y: 52.8))
                        p.addCurve(to: CGPoint(x: 84.6, y: 64.0), control1: CGPoint(x: 89.2, y: 64.8), control2: CGPoint(x: 86.2, y: 66.4))
                        p.addCurve(to: CGPoint(x: 73.2, y: 43.2), control1: CGPoint(x: 81.0, y: 56.6), control2: CGPoint(x: 77.2, y: 49.0))
                        p.addCurve(to: CGPoint(x: 69.8, y: 67.2), control1: CGPoint(x: 72.2, y: 51.4), control2: CGPoint(x: 69.4, y: 59.8))
                        p.addCurve(to: CGPoint(x: 82.8, y: 87.6), control1: CGPoint(x: 75.4, y: 73.0), control2: CGPoint(x: 82.8, y: 79.4))
                        p.addCurve(to: CGPoint(x: 74.6, y: 114.2), control1: CGPoint(x: 82.8, y: 97.6), control2: CGPoint(x: 78.8, y: 106.4))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                    Path { p in p.move(to: CGPoint(x: 60, y: 34.5)); p.addLine(to: CGPoint(x: 60, y: 68.5)) }
                        .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
                    Circle().fill(Color(white: 0.9)).frame(width: 1.7, height: 1.7).position(x: 55.6, y: 70.8)
                    Circle().fill(Color(white: 0.9)).frame(width: 1.7, height: 1.7).position(x: 64.4, y: 70.8)
                    ZStack {
                        Path { p in
                            p.move(to: CGPoint(x: 49.6, y: 74.2))
                            p.addCurve(to: CGPoint(x: 37.6, y: 87.6), control1: CGPoint(x: 43.2, y: 76.0), control2: CGPoint(x: 37.8, y: 80.8))
                            p.addCurve(to: CGPoint(x: 59.4, y: 92.4), control1: CGPoint(x: 37.5, y: 95.8), control2: CGPoint(x: 47.4, y: 99.6))
                            p.addLine(to: CGPoint(x: 59.6, y: 76.4)); p.closeSubpath()
                        }.fill(darkFill.opacity(0.92))
                        Path { p in
                            p.move(to: CGPoint(x: 38.4, y: 84.8))
                            p.addCurve(to: CGPoint(x: 59.4, y: 92.2), control1: CGPoint(x: 37.2, y: 95.2), control2: CGPoint(x: 48.2, y: 99.4))
                        }.stroke(Color.white, style: StrokeStyle(lineWidth: 2.15, lineCap: .round))
                        Path { p in
                            p.move(to: CGPoint(x: 42.8, y: 81.2)); p.addQuadCurve(to: CGPoint(x: 54.0, y: 80.2), control: CGPoint(x: 48.2, y: 78.6))
                        }.stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
                    }
                    .scaleEffect(x: cheekLSX, y: cheekLSY, anchor: UnitPoint(x: 49.0 / 120.0, y: 85.0 / 164.0))
                    .rotationEffect(.degrees(Double(-jiggleL) * 3.2), anchor: UnitPoint(x: 49.0 / 120.0, y: 85.0 / 164.0))
                    .offset(x: -jiggleL * 1.1, y: cheekLY)

                    ZStack {
                        Path { p in
                            p.move(to: CGPoint(x: 70.4, y: 74.2))
                            p.addCurve(to: CGPoint(x: 82.4, y: 87.6), control1: CGPoint(x: 76.8, y: 76.0), control2: CGPoint(x: 82.2, y: 80.8))
                            p.addCurve(to: CGPoint(x: 60.6, y: 92.4), control1: CGPoint(x: 82.5, y: 95.8), control2: CGPoint(x: 72.6, y: 99.6))
                            p.addLine(to: CGPoint(x: 60.4, y: 76.4)); p.closeSubpath()
                        }.fill(darkFill.opacity(0.92))
                        Path { p in
                            p.move(to: CGPoint(x: 81.6, y: 84.8))
                            p.addCurve(to: CGPoint(x: 60.6, y: 92.2), control1: CGPoint(x: 82.8, y: 95.2), control2: CGPoint(x: 71.8, y: 99.4))
                        }.stroke(Color.white, style: StrokeStyle(lineWidth: 2.15, lineCap: .round))
                        Path { p in
                            p.move(to: CGPoint(x: 77.2, y: 81.2)); p.addQuadCurve(to: CGPoint(x: 66.0, y: 80.2), control: CGPoint(x: 71.8, y: 78.6))
                        }.stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
                    }
                    .scaleEffect(x: cheekRSX, y: cheekRSY, anchor: UnitPoint(x: 71.0 / 120.0, y: 85.0 / 164.0))
                    .rotationEffect(.degrees(Double(jiggleR) * 3.2), anchor: UnitPoint(x: 71.0 / 120.0, y: 85.0 / 164.0))
                    .offset(x: jiggleR * 1.1, y: cheekRY)

                    Path { p in
                        p.move(to: CGPoint(x: 60, y: 76.2)); p.addLine(to: CGPoint(x: 60, y: 93.0))
                    }
                    .stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 1.55, lineCap: .round))
                    .rotationEffect(.degrees(Double(-sway * ya.afterEnv) * 3.5), anchor: UnitPoint(x: 0.5, y: 84.0 / 164.0))
                    .offset(x: -sway * ya.afterEnv * 1.0, y: -abs(sway) * ya.afterEnv * 0.9)

                    Path { p in
                        p.move(to: CGPoint(x: 58.4, y: 94.0)); p.addCurve(to: CGPoint(x: 55.2, y: 114.2), control1: CGPoint(x: 56.4, y: 101.8), control2: CGPoint(x: 55.4, y: 108.4))
                        p.move(to: CGPoint(x: 61.6, y: 94.0)); p.addCurve(to: CGPoint(x: 64.8, y: 114.2), control1: CGPoint(x: 63.6, y: 101.8), control2: CGPoint(x: 64.6, y: 108.4))
                    }
                    .stroke(Color(white: 0.84), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))

                    lowerLegView(isLeft: true, kneeY: 114.2, footY: 147.2, rearHeel: true)
                        .offset(x: leftLift * 1.0, y: -leftLift * 3.4)
                        .rotationEffect(.degrees(Double(-leftLift) * 4.2), anchor: UnitPoint(x: 51.0 / 120.0, y: 114.0 / 164.0))
                    lowerLegView(isLeft: false, kneeY: 114.2, footY: 147.2, rearHeel: true)
                        .offset(x: -rightLift * 1.0, y: -rightLift * 3.4)
                        .rotationEffect(.degrees(Double(rightLift) * 4.2), anchor: UnitPoint(x: 69.0 / 120.0, y: 114.0 / 164.0))
                }
                .compositingGroup().opacity(0.56)

                let backBand = Path { p in
                    p.move(to: CGPoint(x: 47.4, y: 47.8)); p.addQuadCurve(to: CGPoint(x: 72.6, y: 47.8), control: CGPoint(x: 60, y: 50.0))
                    p.addLine(to: CGPoint(x: 72.0, y: 52.0)); p.addQuadCurve(to: CGPoint(x: 48.0, y: 52.0), control: CGPoint(x: 60, y: 54.0)); p.closeSubpath()
                }
                Path { p in
                    p.move(to: CGPoint(x: 50.6, y: 35.0)); p.addLine(to: CGPoint(x: 52.0, y: 47.8))
                    p.move(to: CGPoint(x: 69.4, y: 35.0)); p.addLine(to: CGPoint(x: 68.0, y: 47.8))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
                backBand.fill(darkFill.opacity(0.92))
                backBand.fill(pink.opacity(0.34))
                backBand.stroke(pink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                RoundedRectangle(cornerRadius: 0.8).fill(darkFill).overlay(RoundedRectangle(cornerRadius: 0.8).stroke(Color.white, lineWidth: 1.05))
                    .frame(width: 3.6, height: 4.0).position(x: 60, y: 50.8)

                let pony = Path { p in
                    p.move(to: CGPoint(x: 60, y: 24.4))
                    p.addCurve(to: CGPoint(x: 56.6, y: 44.2), control1: CGPoint(x: 54.8, y: 27.6), control2: CGPoint(x: 54.4, y: 36.2))
                    p.addCurve(to: CGPoint(x: 60, y: 51.0), control1: CGPoint(x: 57.4, y: 47.0), control2: CGPoint(x: 58.6, y: 49.4))
                    p.addCurve(to: CGPoint(x: 63.4, y: 44.2), control1: CGPoint(x: 61.4, y: 49.4), control2: CGPoint(x: 62.6, y: 47.0))
                    p.addCurve(to: CGPoint(x: 60, y: 24.4), control1: CGPoint(x: 65.6, y: 36.2), control2: CGPoint(x: 65.2, y: 27.6))
                    p.closeSubpath()
                }
                ZStack {
                    pony.fill(darkFill)
                    pony.stroke(Color.white, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                }
                .rotationEffect(.degrees(Double(sway) * 10.0), anchor: UnitPoint(x: 0.5, y: 24.4 / 164.0))
                Ellipse().fill(pink).frame(width: 5.2, height: 3.8).position(x: 60, y: 24.4)

                Path { p in
                    p.move(to: CGPoint(x: 34.2, y: 82.2)); p.addQuadCurve(to: CGPoint(x: 34.4, y: 94.2), control: CGPoint(x: 30.8, y: 88.2))
                    p.move(to: CGPoint(x: 31.2, y: 84.4)); p.addQuadCurve(to: CGPoint(x: 31.4, y: 92.0), control: CGPoint(x: 28.8, y: 88.2))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                .offset(x: -1.4 * max(0, jiggleL), y: cheekLY * 0.65)
                .opacity(Double(ya.afterEnv) * (0.18 + 0.78 * Double(max(0, jiggleL))))

                Path { p in
                    p.move(to: CGPoint(x: 85.8, y: 82.2)); p.addQuadCurve(to: CGPoint(x: 85.6, y: 94.2), control: CGPoint(x: 89.2, y: 88.2))
                    p.move(to: CGPoint(x: 88.8, y: 84.4)); p.addQuadCurve(to: CGPoint(x: 88.6, y: 92.0), control: CGPoint(x: 91.2, y: 88.2))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                .offset(x: 1.4 * max(0, jiggleR), y: cheekRY * 0.65)
                .opacity(Double(ya.afterEnv) * (0.18 + 0.78 * Double(max(0, jiggleR))))
                // Exact silhouette-hugging rear leggings + snug ankle pool + prankster hands
                ZStack {
                    rearLeggings.fill(darkFill.opacity(0.94))
                    rearLeggings.fill(pink.opacity(0.32))
                    rearLeggings.stroke(pink, style: StrokeStyle(lineWidth: 2.15, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 43.4, y: 76.2)); p.addQuadCurve(to: CGPoint(x: 76.6, y: 76.2), control: CGPoint(x: 60, y: 79.8))
                    }
                    .stroke(Color.white.opacity(0.80), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 41.8, y: 79.4)); p.addQuadCurve(to: CGPoint(x: 60.0, y: 80.2), control: CGPoint(x: 51.0, y: 82.4))
                        p.addQuadCurve(to: CGPoint(x: 78.2, y: 79.4), control: CGPoint(x: 69.0, y: 82.4))
                        p.move(to: CGPoint(x: 60.0, y: 76.4)); p.addLine(to: CGPoint(x: 60.0, y: 93.8))
                        p.move(to: CGPoint(x: 43.8, y: 82.4)); p.addLine(to: CGPoint(x: 55.4, y: 82.6)); p.addLine(to: CGPoint(x: 54.6, y: 90.4))
                        p.addQuadCurve(to: CGPoint(x: 44.4, y: 90.0), control: CGPoint(x: 49.4, y: 93.0)); p.closeSubpath()
                        p.move(to: CGPoint(x: 76.2, y: 82.4)); p.addLine(to: CGPoint(x: 64.6, y: 82.6)); p.addLine(to: CGPoint(x: 65.4, y: 90.4))
                        p.addQuadCurve(to: CGPoint(x: 75.6, y: 90.0), control: CGPoint(x: 70.6, y: 93.0)); p.closeSubpath()
                    }
                    .stroke(Color.white.opacity(0.54), style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))
                }
                .frame(width: 120, height: 164)
                .scaleEffect(x: 1.0 - ya.yank * 0.12, y: 1.0 - ya.yank * 0.72, anchor: UnitPoint(x: 0.5, y: 141.0 / 164.0))
                .offset(y: ya.yank * 10.0)
                .opacity(ya.upOpacity)

                snugPooledPantsView(yTop: 133.5, showButton: false)
                    .offset(x: -sway * 1.0 * ya.afterEnv, y: ya.poolBounceY - abs(sway) * 0.9 * ya.afterEnv)
                    .rotationEffect(.degrees(Double(-sway * ya.afterEnv) * 2.8), anchor: UnitPoint(x: 0.5, y: 141.0 / 164.0))
                    .opacity(ya.poolOpacity)

                ZStack {
                    handL.fill(darkFill); handL.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 43.2, y: 71.8)); p.addLine(to: CGPoint(x: 48.2, y: 73.2))
                        p.move(to: CGPoint(x: 43.0, y: 75.0)); p.addLine(to: CGPoint(x: 48.6, y: 75.6))
                        p.move(to: CGPoint(x: 43.4, y: 78.0)); p.addLine(to: CGPoint(x: 48.0, y: 77.8))
                    }.stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                }
                .offset(x: ya.handOffsetX, y: ya.handOffsetY).opacity(ya.handOpacity)

                ZStack {
                    handR.fill(darkFill); handR.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 76.8, y: 71.8)); p.addLine(to: CGPoint(x: 71.8, y: 73.2))
                        p.move(to: CGPoint(x: 77.0, y: 75.0)); p.addLine(to: CGPoint(x: 71.4, y: 75.6))
                        p.move(to: CGPoint(x: 76.6, y: 78.0)); p.addLine(to: CGPoint(x: 72.0, y: 77.8))
                    }.stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                }
                .offset(x: -ya.handOffsetX, y: ya.handOffsetY).opacity(ya.handOpacity)
            }
            .offset(x: -sway * 1.6 * ya.afterEnv, y: ya.startleJump - abs(sway) * 1.0)
            .rotationEffect(.degrees(Double(-sway * ya.afterEnv) * 2.8), anchor: UnitPoint(x: 0.5, y: 142.0 / 164.0))
        }
    }
    private func fullBleedMovingLoungeBackdrop(t: Double) -> some View {
        ZStack {
            Color(red: 16.0 / 255.0, green: 11.0 / 255.0, blue: 21.0 / 255.0)
            Path { p in
                p.move(to: CGPoint(x: 0, y: 0)); p.addLine(to: CGPoint(x: 320, y: 0)); p.addLine(to: CGPoint(x: 320, y: 48))
                p.addLine(to: CGPoint(x: 195.2, y: 127.6)); p.addLine(to: CGPoint(x: 124.8, y: 127.6)); p.addLine(to: CGPoint(x: 0, y: 48)); p.closeSubpath()
            }.fill(Color(red: 19.0 / 255.0, green: 13.0 / 255.0, blue: 25.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 0, y: 48)); p.addLine(to: CGPoint(x: 124.8, y: 127.6)); p.addLine(to: CGPoint(x: 124.8, y: 172.4)); p.addLine(to: CGPoint(x: 0, y: 252)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 48)); p.addLine(to: CGPoint(x: 195.2, y: 127.6)); p.addLine(to: CGPoint(x: 195.2, y: 172.4)); p.addLine(to: CGPoint(x: 320, y: 252)); p.closeSubpath()
            }.fill(Color(red: 22.0 / 255.0, green: 15.0 / 255.0, blue: 29.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 124.8, y: 172.4)); p.addLine(to: CGPoint(x: 195.2, y: 172.4))
                p.addLine(to: CGPoint(x: 320, y: 252)); p.addLine(to: CGPoint(x: 320, y: 320))
                p.addLine(to: CGPoint(x: 0, y: 320)); p.addLine(to: CGPoint(x: 0, y: 252)); p.closeSubpath()
            }.fill(Color(red: 11.0 / 255.0, green: 10.0 / 255.0, blue: 16.0 / 255.0))
            Rectangle().fill(Color(red: 13.0 / 255.0, green: 9.0 / 255.0, blue: 18.0 / 255.0))
                .overlay(Rectangle().stroke(Color.white.opacity(0.16), lineWidth: 1.0))
                .frame(width: 70.4, height: 44.8).position(x: 160, y: 150.0)
            RoundedRectangle(cornerRadius: 2.2).fill(Color(red: 20.0 / 255.0, green: 11.0 / 255.0, blue: 24.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 2.2).stroke(pink.opacity(0.86), lineWidth: 1.1))
                .overlay(Text("LOUNGE").font(.system(size: 5.5, weight: .black, design: .rounded)).tracking(1.2).foregroundStyle(pink))
                .frame(width: 46, height: 10.5).position(x: 160, y: 138.2)
            Path { p in
                p.move(to: CGPoint(x: 0, y: 48)); p.addLine(to: CGPoint(x: 124.8, y: 127.6))
                p.move(to: CGPoint(x: 320, y: 48)); p.addLine(to: CGPoint(x: 195.2, y: 127.6))
                p.move(to: CGPoint(x: 0, y: 252)); p.addLine(to: CGPoint(x: 124.8, y: 172.4))
                p.move(to: CGPoint(x: 320, y: 252)); p.addLine(to: CGPoint(x: 195.2, y: 172.4))
            }.stroke(Color.white.opacity(0.26), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 138, y: 172.4)); p.addLine(to: CGPoint(x: 16, y: 320))
                p.move(to: CGPoint(x: 150, y: 172.4)); p.addLine(to: CGPoint(x: 102, y: 320))
                p.move(to: CGPoint(x: 170, y: 172.4)); p.addLine(to: CGPoint(x: 218, y: 320))
                p.move(to: CGPoint(x: 182, y: 172.4)); p.addLine(to: CGPoint(x: 304, y: 320))
            }.stroke(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 0.95, lineCap: .round))
            loungeRecedingDepth(t: t)
        }
    }

    private func syncedWaddleProgress(t: Double, period: Double, start: Double, end: Double, baysPerCycle: Double) -> Double {
        let cycles = floor(t / period)
        let rem = (t - cycles * period) / period
        let frac: Double
        if rem <= start {
            frac = 0.0
        } else if rem >= end {
            frac = 1.0
        } else {
            let x = (rem - start) / (end - start)
            frac = 0.82 * x + 0.18 * (0.5 - 0.5 * cos(.pi * x))
        }
        return (cycles + frac) * (baysPerCycle / 6.0)
    }

    private func syncedDressTieWalkProgress(t: Double) -> Double {
        let period = 4.6
        let cycles = floor(t / period)
        let c = (t - cycles * period) / period
        let w1 = 0.18 / 0.25
        let frac: Double
        if c <= 0.18 {
            let x = c / 0.18
            frac = w1 * (0.72 * x + 0.28 * sin(x * .pi * 0.5))
        } else if c <= 0.93 {
            frac = w1
        } else {
            let x = (c - 0.93) / 0.07
            frac = w1 + (1.0 - w1) * (0.72 * x + 0.28 * (1.0 - cos(x * .pi * 0.5)))
        }
        return (cycles + frac) * (1.0 / 6.0)
    }

    private func syncedBlindfoldWalkProgress(t: Double) -> Double {
        let period = 4.8
        let cycles = floor(t / period)
        let c = (t - cycles * period) / period
        // Continuous waddle with brief slowdown during the 0.44..0.59 stumble
        let baseRate = 1.0 / (1.0 - 0.68 * 0.15 * (2.0 / .pi))
        let frac: Double
        if c <= 0.44 {
            frac = c * baseRate
        } else if c <= 0.59 {
            let s = (c - 0.44) / 0.15
            let stumbleDip = 0.68 * 0.15 * ((1.0 - cos(s * .pi)) / .pi)
            frac = (c - stumbleDip) * baseRate
        } else {
            let fullDip = 0.68 * 0.15 * (2.0 / .pi)
            frac = (c - fullDip) * baseRate
        }
        return (cycles + frac) * (3.0 / 6.0)
    }

    @ViewBuilder
    private func bayOnlookerPerson(t: Double, laughEnv: Double, isLeft: Bool, x: CGFloat, sc: CGFloat, pose: Int, hair: Int, seatedLounge: Bool, recPulse: Double) -> some View {
        let dir: CGFloat = isLeft ? 1.0 : -1.0
        let fillColor = seatedLounge ? Color(red: 18.0 / 255.0, green: 12.0 / 255.0, blue: 24.0 / 255.0) : darkFill
        let headY: CGFloat = seatedLounge ? 152.0 : 157.0
        let legBottom: CGFloat = seatedLounge ? 186.0 : 206.0
        let py: CGFloat = pose == 1 ? headY - 4.5 : (pose == 2 ? headY + 2.6 : headY + 1.2)
        let px: CGFloat = x + (pose == 2 ? 14.2 : 15.6) * dir
        let lPhase = t * (14.2 + Double(pose % 3) * 1.1) + Double(x) * 0.13
        let lBob = CGFloat(-abs(sin(lPhase))) * 3.1 * CGFloat(laughEnv)
        let lTilt = sin(lPhase) * 3.4 * laughEnv
        let lSY = 1.0 + CGFloat(abs(sin(lPhase))) * 0.04 * CGFloat(laughEnv)
        let haP = ((t + Double(x) * 0.02).truncatingRemainder(dividingBy: 1.25)) / 1.25
        ZStack {
            Circle().fill(fillColor).overlay(Circle().stroke(Color.white.opacity(0.74), lineWidth: 1.08))
                .frame(width: 7.8, height: 7.8).position(x: x, y: headY)
            if hair == 1 {
                Path { p in
                    p.move(to: CGPoint(x: x - 3.6 * dir, y: headY - 2.4))
                    p.addLine(to: CGPoint(x: x + 4.8 * dir, y: headY - 1.6))
                    p.addLine(to: CGPoint(x: x + 1.5 * dir, y: headY + 0.2))
                }.stroke(pink, style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
            } else if hair == 2 {
                Path { p in
                    p.move(to: CGPoint(x: x - 3.4 * dir, y: headY - 0.8))
                    p.addQuadCurve(to: CGPoint(x: x - 5.6 * dir, y: headY + 8.6), control: CGPoint(x: x - 7.4 * dir, y: headY + 2.4))
                }.stroke(Color.white.opacity(0.58), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            } else if hair == 3 {
                Circle().fill(fillColor).overlay(Circle().stroke(Color.white.opacity(0.68), lineWidth: 0.95))
                    .frame(width: 3.8, height: 3.8).position(x: x - 2.6 * dir, y: headY - 3.8)
            } else if hair == 4 {
                Path { p in
                    p.move(to: CGPoint(x: x - 4.8, y: headY + 5.5))
                    p.addQuadCurve(to: CGPoint(x: x + 4.8, y: headY + 5.5), control: CGPoint(x: x, y: headY - 6.8))
                }.stroke(Color.white.opacity(0.44), style: StrokeStyle(lineWidth: 1.0, lineCap: .round))
            }
            Path { p in
                if seatedLounge {
                    p.move(to: CGPoint(x: x - 5.6, y: headY + 7)); p.addQuadCurve(to: CGPoint(x: x + 5.6, y: headY + 7), control: CGPoint(x: x, y: headY + 4))
                    p.addLine(to: CGPoint(x: x + 7.0, y: legBottom)); p.addLine(to: CGPoint(x: x - 7.0, y: legBottom)); p.closeSubpath()
                } else {
                    p.move(to: CGPoint(x: x - 5.8, y: headY + 7)); p.addQuadCurve(to: CGPoint(x: x + 5.8, y: headY + 7), control: CGPoint(x: x, y: headY + 4))
                    p.addLine(to: CGPoint(x: x + 7.2, y: 186)); p.addLine(to: CGPoint(x: x + 5.2, y: 206)); p.addLine(to: CGPoint(x: x + 1.5, y: 206))
                    p.addLine(to: CGPoint(x: x, y: 189)); p.addLine(to: CGPoint(x: x - 1.5, y: 206)); p.addLine(to: CGPoint(x: x - 5.2, y: 206))
                    p.addLine(to: CGPoint(x: x - 7.2, y: 186)); p.closeSubpath()
                }
            }
            .fill(fillColor)
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: x - 5.6, y: headY + 7)); p.addQuadCurve(to: CGPoint(x: x + 5.6, y: headY + 7), control: CGPoint(x: x, y: headY + 4))
                    p.addLine(to: CGPoint(x: x + 7.0, y: 186))
                    p.move(to: CGPoint(x: x - 5.6, y: headY + 7)); p.addLine(to: CGPoint(x: x - 7.0, y: 186))
                    if pose <= 2 {
                        p.move(to: CGPoint(x: x + 4.8 * dir, y: headY + 10))
                        p.addLine(to: CGPoint(x: x + 11.0 * dir, y: py + 6.5))
                        p.addLine(to: CGPoint(x: px, y: py + 1.8))
                    } else if pose == 3 {
                        p.move(to: CGPoint(x: x + 4.8 * dir, y: headY + 10)); p.addLine(to: CGPoint(x: x + 14.8 * dir, y: headY + 6.5))
                    } else {
                        p.move(to: CGPoint(x: x + 5.0 * dir, y: headY + 10)); p.addLine(to: CGPoint(x: x + 8.4 * dir, y: headY + 17)); p.addLine(to: CGPoint(x: x + 5.2 * dir, y: headY + 22))
                    }
                }.stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 1.15, lineCap: .round, lineJoin: .round))
            )
            if pose == 0 || pose == 1 {
                RoundedRectangle(cornerRadius: 0.8).fill(pink.opacity(0.48)).overlay(RoundedRectangle(cornerRadius: 0.8).stroke(pink, lineWidth: 1.0))
                    .frame(width: 3.6, height: 5.8).rotationEffect(.degrees(isLeft ? 14 : -14)).position(x: px, y: py)
                Circle().fill(Color.white).frame(width: 1.4, height: 1.4).position(x: px + 0.7 * dir, y: py - 1.4).opacity(recPulse)
            } else if pose == 2 {
                RoundedRectangle(cornerRadius: 0.8).fill(pink.opacity(0.48)).overlay(RoundedRectangle(cornerRadius: 0.8).stroke(pink, lineWidth: 1.0))
                    .frame(width: 6.0, height: 3.8).rotationEffect(.degrees(isLeft ? 8 : -8)).position(x: px, y: py)
                Circle().fill(Color.white).frame(width: 1.3, height: 1.3).position(x: px + 1.4 * dir, y: py - 0.6).opacity(recPulse)
            }
            if pose == 1 || pose == 3 {
                Text("HA").font(.system(size: 4.6, weight: .black, design: .rounded))
                    .foregroundStyle(isLeft ? pink : .white)
                    .position(x: x + 5.0 * dir, y: headY - 8.0 - CGFloat(haP * 9.0))
                    .opacity(sin(haP * .pi) * laughEnv)
            }
        }
        .scaleEffect(x: sc, y: sc * lSY, anchor: UnitPoint(x: x / 320.0, y: legBottom / 320.0))
        .rotationEffect(.degrees(lTilt), anchor: UnitPoint(x: x / 320.0, y: legBottom / 320.0))
        .offset(y: lBob)
    }

    @ViewBuilder
    private func scrollingBayOnlookers(t: Double, laughEnv: Double, variant v: Int, seatedLounge: Bool) -> some View {
        let recPulse = 0.35 + 0.65 * (0.5 + 0.5 * sin(t * 7.5))
        Group {
            if v == 0 {
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: true, x: 86, sc: 1.03, pose: 0, hair: 1, seatedLounge: seatedLounge, recPulse: recPulse)
            } else if v == 1 {
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: true, x: 83, sc: 0.94, pose: 4, hair: 4, seatedLounge: seatedLounge, recPulse: recPulse)
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: false, x: 236, sc: 1.04, pose: 3, hair: 2, seatedLounge: seatedLounge, recPulse: recPulse)
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: false, x: 225, sc: 0.93, pose: 2, hair: 3, seatedLounge: seatedLounge, recPulse: recPulse)
            } else if v == 2 {
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: false, x: 226, sc: 1.02, pose: 1, hair: 3, seatedLounge: seatedLounge, recPulse: recPulse)
            } else if v == 3 {
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: true, x: 82, sc: 0.96, pose: 3, hair: 4, seatedLounge: seatedLounge, recPulse: recPulse)
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: true, x: 93, sc: 1.05, pose: 1, hair: 1, seatedLounge: seatedLounge, recPulse: recPulse)
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: false, x: 233, sc: 0.95, pose: 4, hair: 2, seatedLounge: seatedLounge, recPulse: recPulse)
            } else if v == 4 {
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: true, x: 90, sc: 0.91, pose: 2, hair: 1, seatedLounge: seatedLounge, recPulse: recPulse)
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: false, x: 229, sc: 1.01, pose: 0, hair: 0, seatedLounge: seatedLounge, recPulse: recPulse)
            } else {
                bayOnlookerPerson(t: t, laughEnv: laughEnv, isLeft: true, x: 87, sc: 1.04, pose: 3, hair: 2, seatedLounge: seatedLounge, recPulse: recPulse)
            }
        }
        .opacity(0.86)
    }

    @ViewBuilder
    private func loungeBayArchitecture(variant v: Int) -> some View {
        Path { p in
            p.move(to: CGPoint(x: 73.6, y: 94.9)); p.addLine(to: CGPoint(x: 246.4, y: 94.9))
            p.move(to: CGPoint(x: 73.6, y: 94.9)); p.addLine(to: CGPoint(x: 73.6, y: 205.1))
            p.move(to: CGPoint(x: 246.4, y: 94.9)); p.addLine(to: CGPoint(x: 246.4, y: 205.1))
            p.move(to: CGPoint(x: 73.6, y: 205.1)); p.addLine(to: CGPoint(x: 246.4, y: 205.1))
        }.stroke(Color.white.opacity(0.20), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
        if v % 2 == 0 {
            Path { p in p.move(to: CGPoint(x: 102.0, y: 205.1)); p.addLine(to: CGPoint(x: 218.0, y: 205.1)) }
                .stroke(pink.opacity(0.48), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
        }
        if v == 0 || v == 3 {
            Path { p in
                p.move(to: CGPoint(x: 117.8, y: 121.7)); p.addLine(to: CGPoint(x: 104.8, y: 195.6))
                p.addLine(to: CGPoint(x: 140.8, y: 195.6)); p.addLine(to: CGPoint(x: 127.8, y: 121.7)); p.closeSubpath()
            }.fill(pink.opacity(0.055))
            Path { p in p.move(to: CGPoint(x: 122.8, y: 104.4)); p.addLine(to: CGPoint(x: 122.8, y: 117.2)) }
                .stroke(Color.white.opacity(0.24), lineWidth: 1.0)
            Path { p in
                p.move(to: CGPoint(x: 115.8, y: 121.2)); p.addQuadCurve(to: CGPoint(x: 129.8, y: 121.2), control: CGPoint(x: 122.8, y: 114.2)); p.closeSubpath()
            }.stroke(pink.opacity(0.68), lineWidth: 1.15)
        }
        if v == 1 || v == 3 || v == 4 {
            Path { p in
                p.move(to: CGPoint(x: 192.2, y: 121.7)); p.addLine(to: CGPoint(x: 179.2, y: 195.6))
                p.addLine(to: CGPoint(x: 215.2, y: 195.6)); p.addLine(to: CGPoint(x: 202.2, y: 121.7)); p.closeSubpath()
            }.fill(pink.opacity(0.055))
            Path { p in p.move(to: CGPoint(x: 197.2, y: 104.4)); p.addLine(to: CGPoint(x: 197.2, y: 117.2)) }
                .stroke(Color.white.opacity(0.24), lineWidth: 1.0)
            Path { p in
                p.move(to: CGPoint(x: 190.2, y: 121.2)); p.addQuadCurve(to: CGPoint(x: 204.2, y: 121.2), control: CGPoint(x: 197.2, y: 114.2)); p.closeSubpath()
            }.stroke(pink.opacity(0.68), lineWidth: 1.15)
        }
        if v == 2 {
            Path { p in
                p.move(to: CGPoint(x: 77, y: 122)); p.addLine(to: CGPoint(x: 98, y: 130)); p.addLine(to: CGPoint(x: 98, y: 148)); p.addLine(to: CGPoint(x: 77, y: 145)); p.closeSubpath()
            }.fill(Color(red: 27.0 / 255.0, green: 16.0 / 255.0, blue: 38.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 77, y: 122)); p.addLine(to: CGPoint(x: 98, y: 130)); p.addLine(to: CGPoint(x: 98, y: 148)); p.addLine(to: CGPoint(x: 77, y: 145)); p.closeSubpath()
                }.stroke(pink.opacity(0.62), lineWidth: 1.0))
            Path { p in
                p.move(to: CGPoint(x: 84, y: 176)); p.addLine(to: CGPoint(x: 100, y: 176))
                p.move(to: CGPoint(x: 92, y: 176)); p.addLine(to: CGPoint(x: 92, y: 195))
                p.move(to: CGPoint(x: 87, y: 195)); p.addLine(to: CGPoint(x: 97, y: 195))
            }.stroke(Color.white.opacity(0.42), lineWidth: 1.2)
            Circle().fill(Color(red: 1.0, green: 0.75, blue: 0.51, opacity: 0.78)).frame(width: 3.2, height: 3.2).position(x: 92, y: 173.5)
        } else {
            Path { p in
                p.move(to: CGPoint(x: 76.0, y: 162.9)); p.addLine(to: CGPoint(x: 99.8, y: 159.2)); p.addLine(to: CGPoint(x: 99.8, y: 187.6)); p.addLine(to: CGPoint(x: 76.0, y: 202.5)); p.closeSubpath()
            }.fill(Color(red: 26.0 / 255.0, green: 15.0 / 255.0, blue: 32.0 / 255.0).opacity(0.86))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 76.0, y: 162.9)); p.addLine(to: CGPoint(x: 99.8, y: 159.2)); p.addLine(to: CGPoint(x: 99.8, y: 187.6)); p.addLine(to: CGPoint(x: 76.0, y: 202.5)); p.closeSubpath()
                    p.move(to: CGPoint(x: 73.6, y: 143.4)); p.addLine(to: CGPoint(x: 103.3, y: 145.7))
                }.stroke(pink.opacity(0.58), lineWidth: 1.15))
            if v == 1 || v == 4 {
                Circle().fill(Color(red: 1.0, green: 0.76, blue: 0.53, opacity: 0.80)).frame(width: 3.6, height: 3.6).position(x: 95, y: 171)
            }
        }
        if v == 5 {
            Path { p in
                p.move(to: CGPoint(x: 243, y: 122)); p.addLine(to: CGPoint(x: 222, y: 130)); p.addLine(to: CGPoint(x: 222, y: 148)); p.addLine(to: CGPoint(x: 243, y: 145)); p.closeSubpath()
            }.fill(Color(red: 27.0 / 255.0, green: 16.0 / 255.0, blue: 38.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 243, y: 122)); p.addLine(to: CGPoint(x: 222, y: 130)); p.addLine(to: CGPoint(x: 222, y: 148)); p.addLine(to: CGPoint(x: 243, y: 145)); p.closeSubpath()
                }.stroke(pink.opacity(0.62), lineWidth: 1.0))
            Path { p in
                p.move(to: CGPoint(x: 222, y: 196)); p.addLine(to: CGPoint(x: 222, y: 177))
                p.move(to: CGPoint(x: 238, y: 202)); p.addLine(to: CGPoint(x: 238, y: 181))
                p.move(to: CGPoint(x: 222, y: 182)); p.addQuadCurve(to: CGPoint(x: 238, y: 186), control: CGPoint(x: 230, y: 189))
            }.stroke(pink.opacity(0.72), lineWidth: 1.25)
        } else {
            Path { p in
                p.move(to: CGPoint(x: 244.0, y: 162.9)); p.addLine(to: CGPoint(x: 220.2, y: 159.2)); p.addLine(to: CGPoint(x: 220.2, y: 187.6)); p.addLine(to: CGPoint(x: 244.0, y: 202.5)); p.closeSubpath()
            }.fill(Color(red: 26.0 / 255.0, green: 15.0 / 255.0, blue: 32.0 / 255.0).opacity(0.86))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 244.0, y: 162.9)); p.addLine(to: CGPoint(x: 220.2, y: 159.2)); p.addLine(to: CGPoint(x: 220.2, y: 187.6)); p.addLine(to: CGPoint(x: 244.0, y: 202.5)); p.closeSubpath()
                    p.move(to: CGPoint(x: 246.4, y: 143.4)); p.addLine(to: CGPoint(x: 216.7, y: 145.7))
                }.stroke(pink.opacity(0.58), lineWidth: 1.15))
            if v == 0 || v == 3 {
                Circle().fill(Color(red: 1.0, green: 0.76, blue: 0.53, opacity: 0.80)).frame(width: 3.6, height: 3.6).position(x: 225, y: 171)
            }
        }
    }

    private func loungeRecedingDepth(t: Double) -> some View {
        let invStart = 1.0 / 3.45
        let invEnd = 1.0 / 0.405
        let walkP = syncedWaddleProgress(t: t, period: 3.6, start: 0.22, end: 0.90, baysPerCycle: 2.0)
        let c = (t.truncatingRemainder(dividingBy: 3.6)) / 3.6
        let laughEnv = smooth01(0.20, 0.25, c) * (1.0 - smooth01(0.90, 0.94, c))
        return ZStack {
            ForEach(0..<6, id: \.self) { idx in
                let total = walkP + Double(idx) / 6.0
                let lap = Int(floor(total))
                let u = total - Double(lap)
                let v = ((idx + lap * 5) % 6 + 6) % 6
                let sc = CGFloat(1.0 / (invStart + u * (invEnd - invStart)))
                let op = min(1.0, u / 0.06) * min(1.0, (1.0 - u) / 0.24)
                ZStack {
                    loungeBayArchitecture(variant: v)
                    scrollingBayOnlookers(t: t, laughEnv: laughEnv, variant: v, seatedLounge: true)
                }
                .scaleEffect(sc, anchor: UnitPoint(x: 0.5, y: 150.0 / 320.0))
                .opacity(op)
                .zIndex(1.0 - u)
            }
        }
    }
    private func fullBleedMovingCityBlockBackdrop(t: Double) -> some View {
        ZStack {
            Group {
                Color(red: 13.0 / 255.0, green: 11.0 / 255.0, blue: 21.0 / 255.0)
                Circle().fill(Color.white.opacity(0.55)).frame(width: 1.8, height: 1.8).position(x: 116, y: 24)
                Circle().fill(pink.opacity(0.62)).frame(width: 2.0, height: 2.0).position(x: 138, y: 38)
                Circle().fill(Color.white.opacity(0.48)).frame(width: 1.8, height: 1.8).position(x: 194, y: 20)
                Circle().fill(Color.white.opacity(0.42)).frame(width: 2.0, height: 2.0).position(x: 212, y: 40)
                Circle().fill(pink.opacity(0.32)).overlay(Circle().stroke(pink.opacity(0.82), lineWidth: 1.05))
                    .frame(width: 14, height: 14).position(x: 178, y: 27)
                Path { p in
                    p.move(to: CGPoint(x: 108, y: 144)); p.addLine(to: CGPoint(x: 108, y: 110)); p.addLine(to: CGPoint(x: 122, y: 110))
                    p.addLine(to: CGPoint(x: 122, y: 118)); p.addLine(to: CGPoint(x: 134, y: 118)); p.addLine(to: CGPoint(x: 134, y: 100))
                    p.addLine(to: CGPoint(x: 149, y: 100)); p.addLine(to: CGPoint(x: 149, y: 116)); p.addLine(to: CGPoint(x: 160, y: 116))
                    p.addLine(to: CGPoint(x: 160, y: 107)); p.addLine(to: CGPoint(x: 173, y: 107)); p.addLine(to: CGPoint(x: 173, y: 120))
                    p.addLine(to: CGPoint(x: 185, y: 120)); p.addLine(to: CGPoint(x: 185, y: 96)); p.addLine(to: CGPoint(x: 199, y: 96))
                    p.addLine(to: CGPoint(x: 199, y: 115)); p.addLine(to: CGPoint(x: 212, y: 115)); p.addLine(to: CGPoint(x: 212, y: 144)); p.closeSubpath()
                }.fill(Color(red: 19.0 / 255.0, green: 16.0 / 255.0, blue: 29.0 / 255.0))
                Rectangle().fill(Color(red: 1.0, green: 0.80, blue: 0.59, opacity: 0.55)).frame(width: 2.2, height: 2.2).position(x: 139, y: 107)
                Rectangle().fill(pink.opacity(0.52)).frame(width: 2.0, height: 2.0).position(x: 144, y: 113)
                Rectangle().fill(Color(red: 1.0, green: 0.80, blue: 0.59, opacity: 0.50)).frame(width: 2.2, height: 2.2).position(x: 190, y: 103)
            }
            Path { p in
                p.move(to: CGPoint(x: 0, y: 32)); p.addLine(to: CGPoint(x: 46, y: 60)); p.addLine(to: CGPoint(x: 46, y: 52))
                p.addLine(to: CGPoint(x: 88, y: 86)); p.addLine(to: CGPoint(x: 88, y: 94)); p.addLine(to: CGPoint(x: 124.8, y: 124))
                p.addLine(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 0, y: 254)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 36)); p.addLine(to: CGPoint(x: 274, y: 64)); p.addLine(to: CGPoint(x: 274, y: 56))
                p.addLine(to: CGPoint(x: 232, y: 90)); p.addLine(to: CGPoint(x: 232, y: 98)); p.addLine(to: CGPoint(x: 195.2, y: 124))
                p.addLine(to: CGPoint(x: 195.2, y: 172.9)); p.addLine(to: CGPoint(x: 320, y: 254)); p.closeSubpath()
            }.fill(Color(red: 17.0 / 255.0, green: 14.0 / 255.0, blue: 26.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 195.2, y: 172.9))
                p.addLine(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 320, y: 320))
                p.addLine(to: CGPoint(x: 0, y: 320)); p.addLine(to: CGPoint(x: 0, y: 254)); p.closeSubpath()
            }.fill(Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 15.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 0, y: 254)); p.addLine(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 138, y: 172.9)); p.addLine(to: CGPoint(x: 22, y: 320)); p.addLine(to: CGPoint(x: 0, y: 320)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 195.2, y: 172.9)); p.addLine(to: CGPoint(x: 182, y: 172.9)); p.addLine(to: CGPoint(x: 298, y: 320)); p.addLine(to: CGPoint(x: 320, y: 320)); p.closeSubpath()
            }.fill(Color(red: 18.0 / 255.0, green: 15.0 / 255.0, blue: 28.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 0, y: 254)); p.addLine(to: CGPoint(x: 124.8, y: 172.9))
                p.move(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 195.2, y: 172.9))
                p.move(to: CGPoint(x: 138, y: 172.9)); p.addLine(to: CGPoint(x: 22, y: 320))
                p.move(to: CGPoint(x: 182, y: 172.9)); p.addLine(to: CGPoint(x: 298, y: 320))
            }.stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
            cityBlockRecedingDepth(t: t)
        }
    }

    @ViewBuilder
    private func cityBlockBayArchitecture(variant v: Int) -> some View {
        Path { p in
            p.move(to: CGPoint(x: 73.6, y: 206.2)); p.addLine(to: CGPoint(x: 246.4, y: 206.2))
        }.stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
        if v % 2 == 0 {
            Path { p in p.move(to: CGPoint(x: 160.0, y: 195.5)); p.addLine(to: CGPoint(x: 160.0, y: 206.2)) }
                .stroke(pink.opacity(0.74), style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
        }
        if v == 0 {
            Path { p in
                p.move(to: CGPoint(x: 136, y: 118.2)); p.addLine(to: CGPoint(x: 106, y: 206))
                p.addLine(to: CGPoint(x: 178, y: 206)); p.addLine(to: CGPoint(x: 158, y: 118.2)); p.closeSubpath()
            }.fill(pink.opacity(0.05))
            Ellipse().fill(pink.opacity(0.09)).frame(width: 44, height: 4.8).position(x: 144, y: 203.4)
            Path { p in p.move(to: CGPoint(x: 88.5, y: 117.1)); p.addLine(to: CGPoint(x: 137.0, y: 117.1)) }
                .stroke(Color.white.opacity(0.26), lineWidth: 1.0)
            Capsule().fill(pink.opacity(0.82)).frame(width: 24, height: 3.0).position(x: 147, y: 116.7)
        } else if v == 3 {
            Path { p in
                p.move(to: CGPoint(x: 162, y: 118.2)); p.addLine(to: CGPoint(x: 142, y: 206))
                p.addLine(to: CGPoint(x: 214, y: 206)); p.addLine(to: CGPoint(x: 184, y: 118.2)); p.closeSubpath()
            }.fill(pink.opacity(0.05))
            Ellipse().fill(pink.opacity(0.09)).frame(width: 44, height: 4.8).position(x: 176, y: 203.4)
            Path { p in p.move(to: CGPoint(x: 231.5, y: 117.1)); p.addLine(to: CGPoint(x: 183.0, y: 117.1)) }
                .stroke(Color.white.opacity(0.26), lineWidth: 1.0)
            Capsule().fill(pink.opacity(0.82)).frame(width: 24, height: 3.0).position(x: 173, y: 116.7)
        }
        // Left urban building
        if v == 2 {
            Path { p in
                p.move(to: CGPoint(x: 73.6, y: 92)); p.addLine(to: CGPoint(x: 104, y: 112)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 8.0 / 255.0, green: 7.0 / 255.0, blue: 15.0 / 255.0))
            RoundedRectangle(cornerRadius: 1.8).fill(Color(red: 23.0 / 255.0, green: 12.0 / 255.0, blue: 30.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 1.8).stroke(pink, lineWidth: 1.1))
                .overlay(Text("DELI").font(.system(size: 4.0, weight: .black)).foregroundStyle(pink))
                .frame(width: 12, height: 20).position(x: 102.5, y: 132)
            RoundedRectangle(cornerRadius: 1.0).fill(Color(red: 16.0 / 255.0, green: 14.0 / 255.0, blue: 24.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 1.0).stroke(Color.white.opacity(0.38), lineWidth: 0.9))
                .frame(width: 5.5, height: 10.5).position(x: 99.2, y: 190.2)
        } else {
            let topY: CGFloat = (v == 0 || v == 3) ? 74 : (v == 5 ? 96 : 84)
            let bFill = (v % 2 == 0) ? Color(red: 20.0 / 255.0, green: 16.0 / 255.0, blue: 32.0 / 255.0) : Color(red: 18.0 / 255.0, green: 15.0 / 255.0, blue: 28.0 / 255.0)
            Path { p in
                p.move(to: CGPoint(x: 73.6, y: topY)); p.addLine(to: CGPoint(x: 104, y: topY + 24)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
            }.fill(bFill)
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 73.6, y: topY)); p.addLine(to: CGPoint(x: 104, y: topY + 24)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.26), lineWidth: 1.1))
            if v != 5 {
                let litTop = (v == 0 || v == 3 || v == 4)
                Path { p in
                    p.move(to: CGPoint(x: 78.4, y: 107.9)); p.addLine(to: CGPoint(x: 96.8, y: 117.4)); p.addLine(to: CGPoint(x: 96.8, y: 133.2)); p.addLine(to: CGPoint(x: 78.4, y: 128.3)); p.closeSubpath()
                }.fill(litTop ? pink.opacity(0.20) : Color(red: 11.0 / 255.0, green: 9.0 / 255.0, blue: 19.0 / 255.0))
                    .overlay(Path { p in
                        p.move(to: CGPoint(x: 78.4, y: 107.9)); p.addLine(to: CGPoint(x: 96.8, y: 117.4)); p.addLine(to: CGPoint(x: 96.8, y: 133.2)); p.addLine(to: CGPoint(x: 78.4, y: 128.3)); p.closeSubpath()
                    }.stroke(litTop ? pink.opacity(0.68) : Color.white.opacity(0.22), lineWidth: 1.05))
                if v == 0 || v == 3 {
                    Circle().fill(darkFill).overlay(Circle().stroke(Color.white.opacity(0.66), lineWidth: 0.85)).frame(width: 4.2, height: 4.2).position(x: 87.6, y: 123.5)
                }
            }
            let litMid = (v == 1 || v == 4 || v == 5)
            Path { p in
                p.move(to: CGPoint(x: 78.4, y: 139.6)); p.addLine(to: CGPoint(x: 96.8, y: 142.0)); p.addLine(to: CGPoint(x: 96.8, y: 157.8)); p.addLine(to: CGPoint(x: 78.4, y: 160.0)); p.closeSubpath()
            }.fill(litMid ? Color(red: 1.0, green: 0.76, blue: 0.57, opacity: 0.16) : Color(red: 11.0 / 255.0, green: 9.0 / 255.0, blue: 19.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 78.4, y: 139.6)); p.addLine(to: CGPoint(x: 96.8, y: 142.0)); p.addLine(to: CGPoint(x: 96.8, y: 157.8)); p.addLine(to: CGPoint(x: 78.4, y: 160.0)); p.closeSubpath()
                }.stroke(litMid ? Color.white.opacity(0.36) : Color.white.opacity(0.20), lineWidth: 1.0))
            if v == 1 || v == 4 {
                Path { p in
                    p.move(to: CGPoint(x: 75.5, y: 132)); p.addLine(to: CGPoint(x: 100.5, y: 137.5)); p.addLine(to: CGPoint(x: 77, y: 145))
                    p.move(to: CGPoint(x: 82, y: 133.5)); p.addLine(to: CGPoint(x: 82, y: 142))
                    p.move(to: CGPoint(x: 92, y: 135.8)); p.addLine(to: CGPoint(x: 92, y: 142.5))
                }.stroke(Color.white.opacity(0.34), lineWidth: 0.9)
            }
        }
        // Right urban building
        if v == 5 {
            Path { p in
                p.move(to: CGPoint(x: 246.4, y: 92)); p.addLine(to: CGPoint(x: 216, y: 112)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 8.0 / 255.0, green: 7.0 / 255.0, blue: 15.0 / 255.0))
            RoundedRectangle(cornerRadius: 1.8).fill(Color(red: 23.0 / 255.0, green: 12.0 / 255.0, blue: 30.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 1.8).stroke(pink, lineWidth: 1.1))
                .overlay(Text("LIVE").font(.system(size: 4.0, weight: .black)).foregroundStyle(Color.white))
                .frame(width: 12, height: 20).position(x: 217.5, y: 130)
            Path { p in
                p.move(to: CGPoint(x: 220, y: 197)); p.addLine(to: CGPoint(x: 220, y: 189))
                p.move(to: CGPoint(x: 217.5, y: 192)); p.addLine(to: CGPoint(x: 222.5, y: 192))
            }.stroke(pink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
        } else {
            let topY: CGFloat = (v == 1 || v == 4) ? 74 : (v == 2 ? 98 : 84)
            let bFill = (v % 2 == 1) ? Color(red: 20.0 / 255.0, green: 16.0 / 255.0, blue: 32.0 / 255.0) : Color(red: 18.0 / 255.0, green: 15.0 / 255.0, blue: 28.0 / 255.0)
            Path { p in
                p.move(to: CGPoint(x: 246.4, y: topY)); p.addLine(to: CGPoint(x: 216, y: topY + 24)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
            }.fill(bFill)
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 246.4, y: topY)); p.addLine(to: CGPoint(x: 216, y: topY + 24)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.26), lineWidth: 1.1))
            if v != 2 {
                let litTop = (v == 1 || v == 3)
                Path { p in
                    p.move(to: CGPoint(x: 241.6, y: 107.9)); p.addLine(to: CGPoint(x: 223.2, y: 117.4)); p.addLine(to: CGPoint(x: 223.2, y: 133.2)); p.addLine(to: CGPoint(x: 241.6, y: 128.3)); p.closeSubpath()
                }.fill(litTop ? pink.opacity(0.20) : Color(red: 11.0 / 255.0, green: 9.0 / 255.0, blue: 19.0 / 255.0))
                    .overlay(Path { p in
                        p.move(to: CGPoint(x: 241.6, y: 107.9)); p.addLine(to: CGPoint(x: 223.2, y: 117.4)); p.addLine(to: CGPoint(x: 223.2, y: 133.2)); p.addLine(to: CGPoint(x: 241.6, y: 128.3)); p.closeSubpath()
                    }.stroke(litTop ? pink.opacity(0.68) : Color.white.opacity(0.22), lineWidth: 1.05))
                if v == 1 {
                    Circle().fill(darkFill).overlay(Circle().stroke(Color.white.opacity(0.66), lineWidth: 0.85)).frame(width: 4.2, height: 4.2).position(x: 232.4, y: 123.5)
                }
            }
            let litMid = (v == 0 || v == 2 || v == 4)
            Path { p in
                p.move(to: CGPoint(x: 241.6, y: 139.6)); p.addLine(to: CGPoint(x: 223.2, y: 142.0)); p.addLine(to: CGPoint(x: 223.2, y: 157.8)); p.addLine(to: CGPoint(x: 241.6, y: 160.0)); p.closeSubpath()
            }.fill(litMid ? Color(red: 1.0, green: 0.76, blue: 0.57, opacity: 0.16) : Color(red: 11.0 / 255.0, green: 9.0 / 255.0, blue: 19.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 241.6, y: 139.6)); p.addLine(to: CGPoint(x: 223.2, y: 142.0)); p.addLine(to: CGPoint(x: 223.2, y: 157.8)); p.addLine(to: CGPoint(x: 241.6, y: 160.0)); p.closeSubpath()
                }.stroke(litMid ? Color.white.opacity(0.36) : Color.white.opacity(0.20), lineWidth: 1.0))
            if v == 4 {
                Circle().fill(darkFill).overlay(Circle().stroke(Color.white.opacity(0.66), lineWidth: 0.85)).frame(width: 4.2, height: 4.2).position(x: 232.4, y: 151.6)
            }
            if v == 0 || v == 3 {
                Path { p in
                    p.move(to: CGPoint(x: 244.5, y: 132)); p.addLine(to: CGPoint(x: 219.5, y: 137.5)); p.addLine(to: CGPoint(x: 243, y: 145))
                    p.move(to: CGPoint(x: 238, y: 133.5)); p.addLine(to: CGPoint(x: 238, y: 142))
                    p.move(to: CGPoint(x: 228, y: 135.8)); p.addLine(to: CGPoint(x: 228, y: 142.5))
                }.stroke(Color.white.opacity(0.34), lineWidth: 0.9)
            }
        }
    }

    private func cityBlockRecedingDepth(t: Double) -> some View {
        let invStart = 1.0 / 3.45
        let invEnd = 1.0 / 0.405
        let walkP = syncedWaddleProgress(t: t, period: 4.2, start: 0.31, end: 0.91, baysPerCycle: 2.0)
        let c = (t.truncatingRemainder(dividingBy: 4.2)) / 4.2
        let laughEnv = smooth01(0.18, 0.24, c) * (1.0 - smooth01(0.90, 0.95, c))
        return ZStack {
            ForEach(0..<6, id: \.self) { idx in
                let total = walkP + Double(idx) / 6.0
                let lap = Int(floor(total))
                let u = total - Double(lap)
                let v = ((idx + lap * 5) % 6 + 6) % 6
                let sc = CGFloat(1.0 / (invStart + u * (invEnd - invStart)))
                let op = min(1.0, u / 0.06) * min(1.0, (1.0 - u) / 0.24)
                ZStack {
                    cityBlockBayArchitecture(variant: v)
                    scrollingBayOnlookers(t: t, laughEnv: laughEnv, variant: v, seatedLounge: false)
                }
                .scaleEffect(sc, anchor: UnitPoint(x: 0.5, y: 150.0 / 320.0))
                .opacity(op)
                .zIndex(1.0 - u)
            }
        }
    }

    private func fullBleedMovingStreetBackdrop(t: Double, forDressTie: Bool = false) -> some View {
        ZStack {
            Group {
                Color(red: 14.0 / 255.0, green: 12.0 / 255.0, blue: 22.0 / 255.0)
                Circle().fill(Color.white.opacity(0.52)).frame(width: 1.8, height: 1.8).position(x: 114, y: 18)
                Circle().fill(pink.opacity(0.62)).frame(width: 2.0, height: 2.0).position(x: 146, y: 28)
                Circle().fill(Color.white.opacity(0.48)).frame(width: 1.8, height: 1.8).position(x: 196, y: 21)
                Circle().fill(Color.white.opacity(0.42)).frame(width: 2.0, height: 2.0).position(x: 218, y: 36)
                Path { p in
                    p.move(to: CGPoint(x: 108, y: 144)); p.addLine(to: CGPoint(x: 108, y: 108)); p.addLine(to: CGPoint(x: 120, y: 108))
                    p.addLine(to: CGPoint(x: 120, y: 120)); p.addLine(to: CGPoint(x: 132, y: 120)); p.addLine(to: CGPoint(x: 132, y: 98))
                    p.addLine(to: CGPoint(x: 146, y: 98)); p.addLine(to: CGPoint(x: 146, y: 116)); p.addLine(to: CGPoint(x: 156, y: 116))
                    p.addLine(to: CGPoint(x: 156, y: 105)); p.addLine(to: CGPoint(x: 168, y: 105)); p.addLine(to: CGPoint(x: 168, y: 119))
                    p.addLine(to: CGPoint(x: 179, y: 119)); p.addLine(to: CGPoint(x: 179, y: 95)); p.addLine(to: CGPoint(x: 193, y: 95))
                    p.addLine(to: CGPoint(x: 193, y: 114)); p.addLine(to: CGPoint(x: 204, y: 114)); p.addLine(to: CGPoint(x: 204, y: 106))
                    p.addLine(to: CGPoint(x: 214, y: 106)); p.addLine(to: CGPoint(x: 214, y: 144)); p.closeSubpath()
                }.fill(Color(red: 20.0 / 255.0, green: 16.0 / 255.0, blue: 32.0 / 255.0))
                Rectangle().fill(Color(red: 1.0, green: 0.80, blue: 0.59, opacity: 0.55)).frame(width: 2.2, height: 2.2).position(x: 137, y: 105)
                Rectangle().fill(pink.opacity(0.55)).frame(width: 2.2, height: 2.2).position(x: 142, y: 111)
                Rectangle().fill(Color(red: 1.0, green: 0.80, blue: 0.59, opacity: 0.52)).frame(width: 2.2, height: 2.2).position(x: 184, y: 102)
            }
            Path { p in
                p.move(to: CGPoint(x: 0, y: 36)); p.addLine(to: CGPoint(x: 44, y: 62)); p.addLine(to: CGPoint(x: 44, y: 54))
                p.addLine(to: CGPoint(x: 88, y: 86)); p.addLine(to: CGPoint(x: 88, y: 94)); p.addLine(to: CGPoint(x: 124.8, y: 124))
                p.addLine(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 0, y: 254)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 40)); p.addLine(to: CGPoint(x: 274, y: 68)); p.addLine(to: CGPoint(x: 274, y: 60))
                p.addLine(to: CGPoint(x: 232, y: 92)); p.addLine(to: CGPoint(x: 232, y: 98)); p.addLine(to: CGPoint(x: 195.2, y: 124))
                p.addLine(to: CGPoint(x: 195.2, y: 172.9)); p.addLine(to: CGPoint(x: 320, y: 254)); p.closeSubpath()
            }.fill(Color(red: 18.0 / 255.0, green: 15.0 / 255.0, blue: 28.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 195.2, y: 172.9))
                p.addLine(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 320, y: 320))
                p.addLine(to: CGPoint(x: 0, y: 320)); p.addLine(to: CGPoint(x: 0, y: 254)); p.closeSubpath()
            }.fill(Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 17.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 0, y: 254)); p.addLine(to: CGPoint(x: 124.8, y: 172.9)); p.addLine(to: CGPoint(x: 138, y: 172.9)); p.addLine(to: CGPoint(x: 22, y: 320)); p.addLine(to: CGPoint(x: 0, y: 320)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 195.2, y: 172.9)); p.addLine(to: CGPoint(x: 182, y: 172.9)); p.addLine(to: CGPoint(x: 298, y: 320)); p.addLine(to: CGPoint(x: 320, y: 320)); p.closeSubpath()
            }.fill(Color(red: 19.0 / 255.0, green: 16.0 / 255.0, blue: 29.0 / 255.0))
            Path { p in
                p.move(to: CGPoint(x: 0, y: 254)); p.addLine(to: CGPoint(x: 124.8, y: 172.9))
                p.move(to: CGPoint(x: 320, y: 254)); p.addLine(to: CGPoint(x: 195.2, y: 172.9))
                p.move(to: CGPoint(x: 138, y: 172.9)); p.addLine(to: CGPoint(x: 22, y: 320))
                p.move(to: CGPoint(x: 150, y: 172.9)); p.addLine(to: CGPoint(x: 102, y: 320))
                p.move(to: CGPoint(x: 170, y: 172.9)); p.addLine(to: CGPoint(x: 218, y: 320))
                p.move(to: CGPoint(x: 182, y: 172.9)); p.addLine(to: CGPoint(x: 298, y: 320))
            }.stroke(Color.white.opacity(0.20), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
            streetAvenueRecedingDepth(t: t, forDressTie: forDressTie)
        }
    }

    @ViewBuilder
    private func streetBayLeftBuilding(variant v: Int) -> some View {
        if v == 0 {
            Path { p in
                p.move(to: CGPoint(x: 73.6, y: 78)); p.addLine(to: CGPoint(x: 104, y: 103)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 21.0 / 255.0, green: 17.0 / 255.0, blue: 34.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 73.6, y: 78)); p.addLine(to: CGPoint(x: 104, y: 103)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.26), lineWidth: 1.1))
            Path { p in
                p.move(to: CGPoint(x: 78, y: 100)); p.addLine(to: CGPoint(x: 96, y: 111)); p.addLine(to: CGPoint(x: 96, y: 125)); p.addLine(to: CGPoint(x: 78, y: 119)); p.closeSubpath()
            }.fill(Color(red: 1.0, green: 0.75, blue: 0.55, opacity: 0.16))
            Path { p in
                p.move(to: CGPoint(x: 75.2, y: 137)); p.addLine(to: CGPoint(x: 101.2, y: 141.5)); p.addLine(to: CGPoint(x: 103.6, y: 147.8)); p.addLine(to: CGPoint(x: 79.2, y: 145.6)); p.closeSubpath()
            }.fill(pink.opacity(0.26)).overlay(Path { p in
                p.move(to: CGPoint(x: 75.2, y: 137)); p.addLine(to: CGPoint(x: 101.2, y: 141.5)); p.addLine(to: CGPoint(x: 103.6, y: 147.8)); p.addLine(to: CGPoint(x: 79.2, y: 145.6)); p.closeSubpath()
            }.stroke(pink.opacity(0.78), lineWidth: 1.15))
            Path { p in
                p.move(to: CGPoint(x: 78, y: 148)); p.addLine(to: CGPoint(x: 98.5, y: 149.2)); p.addLine(to: CGPoint(x: 98.5, y: 182)); p.addLine(to: CGPoint(x: 78, y: 193)); p.closeSubpath()
            }.fill(pink.opacity(0.10)).overlay(Path { p in
                p.move(to: CGPoint(x: 78, y: 148)); p.addLine(to: CGPoint(x: 98.5, y: 149.2)); p.addLine(to: CGPoint(x: 98.5, y: 182)); p.addLine(to: CGPoint(x: 78, y: 193)); p.closeSubpath()
            }.stroke(Color.white.opacity(0.30), lineWidth: 1.05))
        } else if v == 2 {
            Path { p in
                p.move(to: CGPoint(x: 73.6, y: 96)); p.addLine(to: CGPoint(x: 104, y: 114)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 9.0 / 255.0, green: 7.0 / 255.0, blue: 16.0 / 255.0))
            RoundedRectangle(cornerRadius: 2.0).fill(Color(red: 22.0 / 255.0, green: 12.0 / 255.0, blue: 29.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 2.0).stroke(pink, lineWidth: 1.15))
                .overlay(Text("24H").font(.system(size: 4.8, weight: .black)).foregroundStyle(pink))
                .frame(width: 11, height: 24).position(x: 102.5, y: 126)
            Path { p in
                p.move(to: CGPoint(x: 98, y: 197)); p.addLine(to: CGPoint(x: 98, y: 189))
                p.move(to: CGPoint(x: 95.5, y: 192)); p.addLine(to: CGPoint(x: 100.5, y: 192))
            }.stroke(pink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round))
        } else {
            let topY: CGFloat = v == 3 ? 74 : (v == 5 ? 84 : 91)
            Path { p in
                p.move(to: CGPoint(x: 73.6, y: topY)); p.addLine(to: CGPoint(x: 104, y: topY + 22)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 20.0 / 255.0, green: 16.0 / 255.0, blue: 32.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 73.6, y: topY)); p.addLine(to: CGPoint(x: 104, y: topY + 22)); p.addLine(to: CGPoint(x: 104, y: 189)); p.addLine(to: CGPoint(x: 73.6, y: 206.2)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.26), lineWidth: 1.1))
            if v == 4 {
                Path { p in
                    p.move(to: CGPoint(x: 75.5, y: 132)); p.addLine(to: CGPoint(x: 101, y: 138)); p.addLine(to: CGPoint(x: 103.5, y: 145)); p.addLine(to: CGPoint(x: 79.4, y: 142.8)); p.closeSubpath()
                }.fill(pink.opacity(0.24)).overlay(Path { p in
                    p.move(to: CGPoint(x: 75.5, y: 132)); p.addLine(to: CGPoint(x: 101, y: 138)); p.addLine(to: CGPoint(x: 103.5, y: 145)); p.addLine(to: CGPoint(x: 79.4, y: 142.8)); p.closeSubpath()
                }.stroke(pink.opacity(0.78), lineWidth: 1.15))
            }
            Path { p in
                p.move(to: CGPoint(x: 77.5, y: 146)); p.addLine(to: CGPoint(x: 99, y: 148)); p.addLine(to: CGPoint(x: 99, y: 180)); p.addLine(to: CGPoint(x: 77.5, y: 190)); p.closeSubpath()
            }.fill(v == 1 ? Color(red: 1.0, green: 0.80, blue: 0.60, opacity: 0.13) : pink.opacity(0.12))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 77.5, y: 146)); p.addLine(to: CGPoint(x: 99, y: 148)); p.addLine(to: CGPoint(x: 99, y: 180)); p.addLine(to: CGPoint(x: 77.5, y: 190)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.30), lineWidth: 1.0))
            if v == 5 {
                RoundedRectangle(cornerRadius: 1.8).fill(Color(red: 22.0 / 255.0, green: 12.0 / 255.0, blue: 29.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 1.8).stroke(pink, lineWidth: 1.1))
                    .overlay(Text("OPEN").font(.system(size: 3.8, weight: .black)).foregroundStyle(Color.white))
                    .frame(width: 10.5, height: 22).position(x: 102.8, y: 143)
            }
        }
    }

    @ViewBuilder
    private func streetBayRightBuilding(variant v: Int) -> some View {
        if v == 0 {
            Path { p in
                p.move(to: CGPoint(x: 246.4, y: 96)); p.addLine(to: CGPoint(x: 216, y: 114)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 9.0 / 255.0, green: 7.0 / 255.0, blue: 16.0 / 255.0))
            RoundedRectangle(cornerRadius: 2.0).fill(Color(red: 22.0 / 255.0, green: 12.0 / 255.0, blue: 29.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 2.0).stroke(pink, lineWidth: 1.15))
                .overlay(Text("BAR").font(.system(size: 4.5, weight: .black)).foregroundStyle(pink))
                .frame(width: 11.5, height: 23).position(x: 217.2, y: 127.5)
        } else if v == 5 {
            Path { p in
                p.move(to: CGPoint(x: 246.4, y: 106)); p.addLine(to: CGPoint(x: 216, y: 121)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 18.0 / 255.0, green: 14.0 / 255.0, blue: 28.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 246.4, y: 106)); p.addLine(to: CGPoint(x: 216, y: 121)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.24), lineWidth: 1.05))
            Path { p in
                p.move(to: CGPoint(x: 242, y: 132)); p.addLine(to: CGPoint(x: 222, y: 137)); p.addLine(to: CGPoint(x: 222, y: 174)); p.addLine(to: CGPoint(x: 242, y: 184)); p.closeSubpath()
            }.fill(pink.opacity(0.14)).overlay(Path { p in
                p.move(to: CGPoint(x: 242, y: 132)); p.addLine(to: CGPoint(x: 222, y: 137)); p.addLine(to: CGPoint(x: 222, y: 174)); p.addLine(to: CGPoint(x: 242, y: 184)); p.closeSubpath()
            }.stroke(pink.opacity(0.58), lineWidth: 1.0))
        } else {
            let topY: CGFloat = (v == 1 || v == 4) ? 75 : (v == 3 ? 82 : 88)
            Path { p in
                p.move(to: CGPoint(x: 246.4, y: topY)); p.addLine(to: CGPoint(x: 216, y: topY + 23)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
            }.fill(Color(red: 21.0 / 255.0, green: 16.0 / 255.0, blue: 34.0 / 255.0))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 246.4, y: topY)); p.addLine(to: CGPoint(x: 216, y: topY + 23)); p.addLine(to: CGPoint(x: 216, y: 189)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.26), lineWidth: 1.1))
            if v == 2 {
                Path { p in
                    p.move(to: CGPoint(x: 244.6, y: 132)); p.addLine(to: CGPoint(x: 219.1, y: 138)); p.addLine(to: CGPoint(x: 216.5, y: 145)); p.addLine(to: CGPoint(x: 240.6, y: 143)); p.closeSubpath()
                }.fill(pink.opacity(0.24)).overlay(Path { p in
                    p.move(to: CGPoint(x: 244.6, y: 132)); p.addLine(to: CGPoint(x: 219.1, y: 138)); p.addLine(to: CGPoint(x: 216.5, y: 145)); p.addLine(to: CGPoint(x: 240.6, y: 143)); p.closeSubpath()
                }.stroke(pink.opacity(0.78), lineWidth: 1.15))
            } else if v == 3 {
                RoundedRectangle(cornerRadius: 2.0).fill(Color(red: 23.0 / 255.0, green: 12.0 / 255.0, blue: 30.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2.0).stroke(pink, lineWidth: 1.15))
                    .overlay(Text("CLUB").font(.system(size: 4.3, weight: .black)).foregroundStyle(pink))
                    .frame(width: 15, height: 11).position(x: 217.5, y: 136.5)
            } else if v == 4 {
                Path { p in
                    p.move(to: CGPoint(x: 242, y: 124)); p.addLine(to: CGPoint(x: 222, y: 130)); p.addLine(to: CGPoint(x: 242, y: 138))
                    p.move(to: CGPoint(x: 236, y: 126)); p.addLine(to: CGPoint(x: 236, y: 135))
                    p.move(to: CGPoint(x: 228, y: 129)); p.addLine(to: CGPoint(x: 228, y: 136))
                }.stroke(Color.white.opacity(0.32), lineWidth: 0.9)
            }
            Path { p in
                p.move(to: CGPoint(x: 242, y: 148)); p.addLine(to: CGPoint(x: 221.4, y: 148.8)); p.addLine(to: CGPoint(x: 221.4, y: 182)); p.addLine(to: CGPoint(x: 242, y: 192.6)); p.closeSubpath()
            }.fill(v == 2 ? Color(red: 1.0, green: 0.78, blue: 0.59, opacity: 0.13) : pink.opacity(0.12))
                .overlay(Path { p in
                    p.move(to: CGPoint(x: 242, y: 148)); p.addLine(to: CGPoint(x: 221.4, y: 148.8)); p.addLine(to: CGPoint(x: 221.4, y: 182)); p.addLine(to: CGPoint(x: 242, y: 192.6)); p.closeSubpath()
                }.stroke(Color.white.opacity(0.30), lineWidth: 1.0))
        }
    }

    @ViewBuilder
    private func streetBayArchitecture(variant v: Int) -> some View {
        Path { p in p.move(to: CGPoint(x: 73.6, y: 206.2)); p.addLine(to: CGPoint(x: 246.4, y: 206.2)) }
            .stroke(Color.white.opacity(0.22), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
        if v % 2 == 0 {
            Path { p in p.move(to: CGPoint(x: 101.2, y: 206.2)); p.addLine(to: CGPoint(x: 218.8, y: 206.2)) }
                .stroke(pink.opacity(0.60), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
        } else {
            Path { p in
                p.move(to: CGPoint(x: 156, y: 196.5)); p.addLine(to: CGPoint(x: 164, y: 196.5))
                p.addLine(to: CGPoint(x: 165.5, y: 206.2)); p.addLine(to: CGPoint(x: 154.5, y: 206.2)); p.closeSubpath()
            }.fill(pink.opacity(0.28))
        }
        if v == 0 {
            Path { p in
                p.move(to: CGPoint(x: 136, y: 117.5)); p.addLine(to: CGPoint(x: 106, y: 206))
                p.addLine(to: CGPoint(x: 178, y: 206)); p.addLine(to: CGPoint(x: 158, y: 117.5)); p.closeSubpath()
            }.fill(pink.opacity(0.048))
            Ellipse().fill(pink.opacity(0.09)).frame(width: 44, height: 4.8).position(x: 144, y: 203.4)
            Path { p in p.move(to: CGPoint(x: 88.5, y: 116.9)); p.addLine(to: CGPoint(x: 137.0, y: 116.9)) }
                .stroke(Color.white.opacity(0.26), lineWidth: 1.0)
            Capsule().fill(pink.opacity(0.82)).frame(width: 24, height: 3.0).position(x: 147, y: 116.3)
        } else if v == 3 {
            Path { p in
                p.move(to: CGPoint(x: 162, y: 117.5)); p.addLine(to: CGPoint(x: 142, y: 206))
                p.addLine(to: CGPoint(x: 214, y: 206)); p.addLine(to: CGPoint(x: 184, y: 117.5)); p.closeSubpath()
            }.fill(pink.opacity(0.048))
            Ellipse().fill(pink.opacity(0.09)).frame(width: 44, height: 4.8).position(x: 176, y: 203.4)
            Path { p in p.move(to: CGPoint(x: 231.5, y: 116.9)); p.addLine(to: CGPoint(x: 183.0, y: 116.9)) }
                .stroke(Color.white.opacity(0.26), lineWidth: 1.0)
            Capsule().fill(pink.opacity(0.82)).frame(width: 24, height: 3.0).position(x: 173, y: 116.3)
        }
        streetBayLeftBuilding(variant: v)
        streetBayRightBuilding(variant: v)
    }

    private func streetAvenueRecedingDepth(t: Double, forDressTie: Bool = false) -> some View {
        let invStart = 1.0 / 3.45
        let invEnd = 1.0 / 0.405
        let walkP = forDressTie ? syncedDressTieWalkProgress(t: t) : syncedBlindfoldWalkProgress(t: t)
        let seed = forDressTie ? 0 : 3
        let c46 = (t.truncatingRemainder(dividingBy: 4.6)) / 4.6
        let laughEnv = forDressTie ? (smooth01(0.20, 0.25, c46) * (1.0 - smooth01(0.91, 0.95, c46))) : 1.0
        return ZStack {
            ForEach(0..<6, id: \.self) { idx in
                let total = walkP + Double(idx) / 6.0
                let lap = Int(floor(total))
                let u = total - Double(lap)
                let v = ((idx + lap * 5 + seed) % 6 + 6) % 6
                let sc = CGFloat(1.0 / (invStart + u * (invEnd - invStart)))
                let op = min(1.0, u / 0.06) * min(1.0, (1.0 - u) / 0.24)
                ZStack {
                    streetBayArchitecture(variant: v)
                    scrollingBayOnlookers(t: t, laughEnv: laughEnv, variant: v, seatedLounge: false)
                }
                .scaleEffect(sc, anchor: UnitPoint(x: 0.5, y: 150.0 / 320.0))
                .opacity(op)
                .zIndex(1.0 - u)
            }
        }
    }
    private func fullBleedLoungeBackdrop(t: Double) -> some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 18.0 / 255.0, green: 12.0 / 255.0, blue: 22.0 / 255.0),
                    Color(red: 15.0 / 255.0, green: 11.0 / 255.0, blue: 19.0 / 255.0),
                    Color(red: 11.0 / 255.0, green: 10.0 / 255.0, blue: 15.0 / 255.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            Path { p in
                p.move(to: CGPoint(x: 0, y: 16)); p.addLine(to: CGPoint(x: 320, y: 16))
                p.move(to: CGPoint(x: 0, y: 38)); p.addLine(to: CGPoint(x: 320, y: 38))
                p.move(to: CGPoint(x: 64, y: 0)); p.addLine(to: CGPoint(x: 64, y: 62))
                p.move(to: CGPoint(x: 256, y: 0)); p.addLine(to: CGPoint(x: 256, y: 62))
            }
            .stroke(Color.white.opacity(0.10), lineWidth: 1.0)

            Path { p in
                p.move(to: CGPoint(x: 114, y: 48)); p.addLine(to: CGPoint(x: 82, y: 220)); p.addLine(to: CGPoint(x: 146, y: 220)); p.closeSubpath()
                p.move(to: CGPoint(x: 160, y: 36)); p.addLine(to: CGPoint(x: 112, y: 220)); p.addLine(to: CGPoint(x: 208, y: 220)); p.closeSubpath()
                p.move(to: CGPoint(x: 206, y: 48)); p.addLine(to: CGPoint(x: 174, y: 220)); p.addLine(to: CGPoint(x: 238, y: 220)); p.closeSubpath()
            }
            .fill(pink.opacity(0.08 + 0.04 * (0.5 + 0.5 * sin(t * 2.2))))

            Path { p in
                p.move(to: CGPoint(x: 114, y: 0)); p.addLine(to: CGPoint(x: 114, y: 42))
                p.move(to: CGPoint(x: 160, y: 0)); p.addLine(to: CGPoint(x: 160, y: 30))
                p.move(to: CGPoint(x: 206, y: 0)); p.addLine(to: CGPoint(x: 206, y: 42))
            }
            .stroke(Color.white.opacity(0.34), lineWidth: 1.1)

            Path { p in
                p.move(to: CGPoint(x: 104, y: 48)); p.addQuadCurve(to: CGPoint(x: 124, y: 48), control: CGPoint(x: 114, y: 38)); p.closeSubpath()
                p.move(to: CGPoint(x: 149, y: 36)); p.addQuadCurve(to: CGPoint(x: 171, y: 36), control: CGPoint(x: 160, y: 25)); p.closeSubpath()
                p.move(to: CGPoint(x: 196, y: 48)); p.addQuadCurve(to: CGPoint(x: 216, y: 48), control: CGPoint(x: 206, y: 38)); p.closeSubpath()
            }
            .fill(Color(red: 22.0 / 255.0, green: 16.0 / 255.0, blue: 28.0 / 255.0))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 104, y: 48)); p.addQuadCurve(to: CGPoint(x: 124, y: 48), control: CGPoint(x: 114, y: 38)); p.closeSubpath()
                    p.move(to: CGPoint(x: 149, y: 36)); p.addQuadCurve(to: CGPoint(x: 171, y: 36), control: CGPoint(x: 160, y: 25)); p.closeSubpath()
                    p.move(to: CGPoint(x: 196, y: 48)); p.addQuadCurve(to: CGPoint(x: 216, y: 48), control: CGPoint(x: 206, y: 38)); p.closeSubpath()
                }.stroke(pink, lineWidth: 1.35)
            )

            ZStack {
                RoundedRectangle(cornerRadius: 3.0)
                    .fill(Color(red: 18.0 / 255.0, green: 11.0 / 255.0, blue: 22.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 3.0).stroke(pink.opacity(0.88), lineWidth: 1.25))
                    .frame(width: 62, height: 14)
                Text("LOUNGE")
                    .font(.system(size: 6.8, weight: .black, design: .rounded))
                    .tracking(1.6)
                    .foregroundStyle(pink)
            }
            .position(x: 160, y: 68)

            Path { p in
                for sy in [98.0, 124.0, 156.0, 220.0] {
                    p.move(to: CGPoint(x: 0, y: sy)); p.addLine(to: CGPoint(x: 320, y: sy))
                }
            }
            .stroke(Color.white.opacity(0.16), lineWidth: 1.1)

            Path { p in
                p.move(to: CGPoint(x: 0, y: 99.5)); p.addLine(to: CGPoint(x: 94, y: 99.5))
                p.move(to: CGPoint(x: 226, y: 99.5)); p.addLine(to: CGPoint(x: 320, y: 99.5))
                p.move(to: CGPoint(x: 0, y: 125.5)); p.addLine(to: CGPoint(x: 94, y: 125.5))
                p.move(to: CGPoint(x: 226, y: 125.5)); p.addLine(to: CGPoint(x: 320, y: 125.5))
            }
            .stroke(pink.opacity(0.45), lineWidth: 1.1)

            Path { p in
                p.move(to: CGPoint(x: 0, y: 162)); p.addLine(to: CGPoint(x: 82, y: 162))
                p.addLine(to: CGPoint(x: 86, y: 220)); p.addLine(to: CGPoint(x: 0, y: 220)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 162)); p.addLine(to: CGPoint(x: 238, y: 162))
                p.addLine(to: CGPoint(x: 234, y: 220)); p.addLine(to: CGPoint(x: 320, y: 220)); p.closeSubpath()
            }
            .fill(Color(red: 24.0 / 255.0, green: 15.0 / 255.0, blue: 28.0 / 255.0).opacity(0.86))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 162)); p.addLine(to: CGPoint(x: 82, y: 162)); p.addLine(to: CGPoint(x: 86, y: 220))
                    p.move(to: CGPoint(x: 320, y: 162)); p.addLine(to: CGPoint(x: 238, y: 162)); p.addLine(to: CGPoint(x: 234, y: 220))
                }.stroke(pink.opacity(0.44), lineWidth: 1.25)
            )
            Path { p in
                p.move(to: CGPoint(x: 36, y: 184)); p.addLine(to: CGPoint(x: 82, y: 184))
                p.move(to: CGPoint(x: 59, y: 184)); p.addLine(to: CGPoint(x: 59, y: 220))
                p.move(to: CGPoint(x: 238, y: 184)); p.addLine(to: CGPoint(x: 284, y: 184))
                p.move(to: CGPoint(x: 261, y: 184)); p.addLine(to: CGPoint(x: 261, y: 220))
            }
            .stroke(Color.white.opacity(0.34), lineWidth: 1.35)

            Rectangle()
                .fill(Color(red: 12.0 / 255.0, green: 11.0 / 255.0, blue: 16.0 / 255.0))
                .frame(width: 320, height: 100)
                .position(x: 160, y: 270)
            Path { p in
                for (x1, x2) in [(96.0, 10.0), (128.0, 82.0), (160.0, 160.0), (192.0, 238.0), (224.0, 310.0)] {
                    p.move(to: CGPoint(x: x1, y: 220)); p.addLine(to: CGPoint(x: x2, y: 320))
                }
                for fy in [244.0, 270.0, 298.0] {
                    p.move(to: CGPoint(x: 0, y: fy)); p.addLine(to: CGPoint(x: 320, y: fy))
                }
            }
            .stroke(Color.white.opacity(0.16), lineWidth: 1.0)
        }
    }

    private func fullBleedMarketBackdrop(t: Double) -> some View {
        let saleTags: [(CGFloat, CGFloat)] = [(80.0, 153.0), (240.0, 153.0), (25.0, 186.0), (295.0, 186.0)]
        return ZStack {
            LinearGradient(
                colors: [
                    Color(red: 14.0 / 255.0, green: 14.0 / 255.0, blue: 20.0 / 255.0),
                    Color(red: 16.0 / 255.0, green: 15.0 / 255.0, blue: 22.0 / 255.0),
                    Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 16.0 / 255.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            Path { p in
                for ry in [16.0, 38.0, 60.0] {
                    p.move(to: CGPoint(x: 0, y: ry)); p.addLine(to: CGPoint(x: 320, y: ry))
                }
                p.move(to: CGPoint(x: 68, y: 0)); p.addLine(to: CGPoint(x: 124, y: 88))
                p.move(to: CGPoint(x: 252, y: 0)); p.addLine(to: CGPoint(x: 196, y: 88))
            }
            .stroke(Color.white.opacity(0.12), lineWidth: 1.0)

            ForEach(0..<3, id: \.self) { i in
                let yPos: CGFloat = [16.0, 38.0, 58.0][i]
                let w: CGFloat = [120.0, 88.0, 58.0][i]
                Capsule()
                    .fill(pink.opacity(0.22))
                    .overlay(Capsule().stroke(pink.opacity(0.74), lineWidth: 1.25))
                    .frame(width: w, height: 4.2)
                    .position(x: 160, y: yPos)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 2.2)
                    .fill(Color(red: 16.0 / 255.0, green: 13.0 / 255.0, blue: 21.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2.2).stroke(pink.opacity(0.88), lineWidth: 1.25))
                    .frame(width: 58, height: 13)
                Text("AISLE 7")
                    .font(.system(size: 6.8, weight: .black, design: .rounded))
                    .tracking(1.2)
                    .foregroundStyle(pink)
            }
            .position(x: 160, y: 72.5)

            Path { p in
                p.move(to: CGPoint(x: 0, y: 62)); p.addLine(to: CGPoint(x: 102, y: 92))
                p.addLine(to: CGPoint(x: 102, y: 226)); p.addLine(to: CGPoint(x: 0, y: 246)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 62)); p.addLine(to: CGPoint(x: 218, y: 92))
                p.addLine(to: CGPoint(x: 218, y: 226)); p.addLine(to: CGPoint(x: 320, y: 246)); p.closeSubpath()
            }
            .fill(Color(red: 18.0 / 255.0, green: 16.0 / 255.0, blue: 24.0 / 255.0).opacity(0.82))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 62)); p.addLine(to: CGPoint(x: 102, y: 92)); p.addLine(to: CGPoint(x: 102, y: 226)); p.addLine(to: CGPoint(x: 0, y: 246))
                    p.move(to: CGPoint(x: 320, y: 62)); p.addLine(to: CGPoint(x: 218, y: 92)); p.addLine(to: CGPoint(x: 218, y: 226)); p.addLine(to: CGPoint(x: 320, y: 246))
                    p.move(to: CGPoint(x: 34, y: 72)); p.addLine(to: CGPoint(x: 34, y: 239))
                    p.move(to: CGPoint(x: 68, y: 82)); p.addLine(to: CGPoint(x: 68, y: 232))
                    p.move(to: CGPoint(x: 286, y: 72)); p.addLine(to: CGPoint(x: 286, y: 239))
                    p.move(to: CGPoint(x: 252, y: 82)); p.addLine(to: CGPoint(x: 252, y: 232))
                    for (yl, yr) in [(102.0, 122.0), (142.0, 154.0), (182.0, 186.0), (216.0, 208.0)] {
                        p.move(to: CGPoint(x: 0, y: yl)); p.addLine(to: CGPoint(x: 102, y: yr))
                        p.move(to: CGPoint(x: 320, y: yl)); p.addLine(to: CGPoint(x: 218, y: yr))
                    }
                }.stroke(Color.white.opacity(0.26), lineWidth: 1.15)
            )

            ForEach(0..<saleTags.count, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 1.0)
                    .fill(pink.opacity(0.42))
                    .overlay(RoundedRectangle(cornerRadius: 1.0).stroke(pink, lineWidth: 0.9))
                    .frame(width: 12, height: 6)
                    .position(x: saleTags[idx].0, y: saleTags[idx].1)
            }

            Path { p in
                p.move(to: CGPoint(x: 102, y: 226)); p.addLine(to: CGPoint(x: 0, y: 246))
                p.addLine(to: CGPoint(x: 0, y: 320)); p.addLine(to: CGPoint(x: 320, y: 320))
                p.addLine(to: CGPoint(x: 320, y: 246)); p.addLine(to: CGPoint(x: 218, y: 226)); p.closeSubpath()
            }
            .fill(Color(red: 12.0 / 255.0, green: 12.0 / 255.0, blue: 17.0 / 255.0))

            Path { p in
                for (x1, x2) in [(124.0, 12.0), (142.0, 84.0), (160.0, 160.0), (178.0, 236.0), (196.0, 308.0)] {
                    p.move(to: CGPoint(x: x1, y: 226)); p.addLine(to: CGPoint(x: x2, y: 320))
                }
                for fy in [250.0, 274.0, 300.0] {
                    p.move(to: CGPoint(x: 0, y: fy)); p.addLine(to: CGPoint(x: 320, y: fy))
                }
            }
            .stroke(Color.white.opacity(0.17), lineWidth: 1.0)

            ForEach(0..<2, id: \.self) { idx in
                let p = ((t / 1.15) + Double(idx) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let y = CGFloat(240.0 + p * 66.0)
                let hw = CGFloat(54.0 + p * 46.0)
                let op = min(1.0, p * 4.0) * min(1.0, (1.0 - p) * 4.0) * 0.55
                Path { path in path.move(to: CGPoint(x: 160 - hw, y: y)); path.addLine(to: CGPoint(x: 160 + hw, y: y)) }
                    .stroke(idx == 0 ? pink.opacity(op) : Color.white.opacity(op * 0.7), lineWidth: 1.2)
            }
        }
    }
    private func waitressScene(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 3.6)) / 3.6
        let ya = evaluateYank(cycle: c, start: 0.13)
        let phase = (t / 1.2) * .pi * 2.0
        let sway = CGFloat(cos(phase)) * ya.afterEnv
        let leftLift = max(0, sway)
        let rightLift = max(0, -sway)
        let yankWobble = Double(ya.startleJump) * 2.2

        return ZStack {
            Ellipse().fill(pink.opacity(0.16)).overlay(Ellipse().stroke(Color.white.opacity(0.2), lineWidth: 0.9))
                .frame(width: 64, height: 6.4).position(x: 60, y: 158)

            yankStreaksView(ya)

            ZStack {
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 22, y: 18.5)); p.addLine(to: CGPoint(x: 98, y: 18.5))
                        p.addQuadCurve(to: CGPoint(x: 60, y: 21.8), control: CGPoint(x: 94, y: 21.8))
                        p.addQuadCurve(to: CGPoint(x: 22, y: 18.5), control: CGPoint(x: 26, y: 21.8))
                        p.closeSubpath()
                    }
                    .fill(darkFill).overlay(Path { p in
                        p.move(to: CGPoint(x: 22, y: 18.5)); p.addLine(to: CGPoint(x: 98, y: 18.5))
                        p.addQuadCurve(to: CGPoint(x: 60, y: 21.8), control: CGPoint(x: 94, y: 21.8))
                        p.addQuadCurve(to: CGPoint(x: 22, y: 18.5), control: CGPoint(x: 26, y: 21.8))
                        p.closeSubpath()
                    }.stroke(pink, lineWidth: 1.85))
                    Path { p in
                        p.move(to: CGPoint(x: 35, y: 6.5)); p.addLine(to: CGPoint(x: 47, y: 6.5)); p.addLine(to: CGPoint(x: 41, y: 13.0)); p.closeSubpath()
                        p.move(to: CGPoint(x: 41, y: 13.0)); p.addLine(to: CGPoint(x: 41, y: 18.2))
                        p.move(to: CGPoint(x: 37.5, y: 18.2)); p.addLine(to: CGPoint(x: 44.5, y: 18.2))
                        p.move(to: CGPoint(x: 73, y: 6.5)); p.addLine(to: CGPoint(x: 85, y: 6.5)); p.addLine(to: CGPoint(x: 79, y: 13.0)); p.closeSubpath()
                        p.move(to: CGPoint(x: 79, y: 13.0)); p.addLine(to: CGPoint(x: 79, y: 18.2))
                        p.move(to: CGPoint(x: 75.5, y: 18.2)); p.addLine(to: CGPoint(x: 82.5, y: 18.2))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 37.4, y: 9.0)); p.addLine(to: CGPoint(x: 44.6, y: 9.0)); p.addLine(to: CGPoint(x: 41, y: 12.6)); p.closeSubpath()
                        p.move(to: CGPoint(x: 75.4, y: 9.0)); p.addLine(to: CGPoint(x: 82.6, y: 9.0)); p.addLine(to: CGPoint(x: 79, y: 12.6)); p.closeSubpath()
                    }
                    .fill(pink.opacity(0.6))
                }
                .rotationEffect(.degrees(Double(sway) * 5.0 + yankWobble), anchor: UnitPoint(x: 0.5, y: 17.0 / 164.0))

                ZStack {
                    Ellipse().fill(darkFill.opacity(0.72)).overlay(Ellipse().stroke(Color.white, lineWidth: 1.85))
                        .frame(width: 10.4, height: 13.4).position(x: 60, y: 31.6)
                    Path { p in
                        p.move(to: CGPoint(x: 57.2, y: 38.0))
                        p.addCurve(to: CGPoint(x: 46.4, y: 41.6), control1: CGPoint(x: 54.8, y: 40.4), control2: CGPoint(x: 51.0, y: 41.4))
                        p.addCurve(to: CGPoint(x: 34.8, y: 21.8), control1: CGPoint(x: 39.8, y: 38.2), control2: CGPoint(x: 35.0, y: 30.8))
                        p.addLine(to: CGPoint(x: 39.4, y: 21.8))
                        p.addCurve(to: CGPoint(x: 47.4, y: 36.8), control1: CGPoint(x: 40.2, y: 28.6), control2: CGPoint(x: 43.2, y: 34.2))
                        p.move(to: CGPoint(x: 46.8, y: 45.4))
                        p.addCurve(to: CGPoint(x: 50.4, y: 68.4), control1: CGPoint(x: 47.6, y: 53.2), control2: CGPoint(x: 50.4, y: 61.4))
                        p.addCurve(to: CGPoint(x: 38.2, y: 87.6), control1: CGPoint(x: 45.2, y: 74.4), control2: CGPoint(x: 38.2, y: 80.2))
                        p.addCurve(to: CGPoint(x: 45.6, y: 116.8), control1: CGPoint(x: 38.2, y: 97.6), control2: CGPoint(x: 41.6, y: 107.6))

                        p.move(to: CGPoint(x: 62.8, y: 38.0))
                        p.addCurve(to: CGPoint(x: 73.6, y: 41.6), control1: CGPoint(x: 65.2, y: 40.4), control2: CGPoint(x: 69.0, y: 41.4))
                        p.addCurve(to: CGPoint(x: 85.2, y: 21.8), control1: CGPoint(x: 80.2, y: 38.2), control2: CGPoint(x: 85.0, y: 30.8))
                        p.addLine(to: CGPoint(x: 80.6, y: 21.8))
                        p.addCurve(to: CGPoint(x: 72.6, y: 36.8), control1: CGPoint(x: 79.8, y: 28.6), control2: CGPoint(x: 76.8, y: 34.2))
                        p.move(to: CGPoint(x: 73.2, y: 45.4))
                        p.addCurve(to: CGPoint(x: 69.6, y: 68.4), control1: CGPoint(x: 72.4, y: 53.2), control2: CGPoint(x: 69.6, y: 61.4))
                        p.addCurve(to: CGPoint(x: 81.8, y: 87.6), control1: CGPoint(x: 74.8, y: 74.4), control2: CGPoint(x: 81.8, y: 80.2))
                        p.addCurve(to: CGPoint(x: 74.4, y: 116.8), control1: CGPoint(x: 81.8, y: 97.6), control2: CGPoint(x: 78.4, y: 107.6))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 50.5, y: 79.8)); p.addCurve(to: CGPoint(x: 58.2, y: 91.4), control1: CGPoint(x: 53.4, y: 83.8), control2: CGPoint(x: 55.8, y: 87.6))
                        p.move(to: CGPoint(x: 69.5, y: 79.8)); p.addCurve(to: CGPoint(x: 61.8, y: 91.4), control1: CGPoint(x: 66.6, y: 83.8), control2: CGPoint(x: 64.2, y: 87.6))
                        p.move(to: CGPoint(x: 58.2, y: 91.4)); p.addCurve(to: CGPoint(x: 55.2, y: 116.8), control1: CGPoint(x: 56.2, y: 100.8), control2: CGPoint(x: 55.4, y: 109.4))
                        p.move(to: CGPoint(x: 61.8, y: 91.4)); p.addCurve(to: CGPoint(x: 64.8, y: 116.8), control1: CGPoint(x: 63.8, y: 100.8), control2: CGPoint(x: 64.6, y: 109.4))
                    }
                    .stroke(Color(white: 0.84), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

                    lowerLegView(isLeft: true, kneeY: 116.8, footY: 152.2)
                        .offset(x: leftLift * 1.2, y: -leftLift * 2.8)
                        .rotationEffect(.degrees(Double(-leftLift) * 4.0), anchor: UnitPoint(x: 51.0 / 120.0, y: 116.0 / 164.0))
                    lowerLegView(isLeft: false, kneeY: 116.8, footY: 152.2)
                        .offset(x: -rightLift * 1.2, y: -rightLift * 2.8)
                        .rotationEffect(.degrees(Double(rightLift) * 4.0), anchor: UnitPoint(x: 69.0 / 120.0, y: 116.0 / 164.0))
                }
                .compositingGroup().opacity(0.54)

                cheekBlushView(y: 33.0, opacity: ya.blushOpacity)
                let wBraJiggle = -abs(sway) * 1.5 * ya.afterEnv + ya.startleJump * 0.65
                skimpyBraView(yShift: 4.5)
                    .scaleEffect(x: 1.0 - wBraJiggle * 0.025, y: 1.0 + wBraJiggle * 0.034, anchor: UnitPoint(x: 0.5, y: 53.0 / 164.0))
                    .offset(x: sway * 0.85, y: wBraJiggle)
                pantsAndHandsView(ya, sway: sway, yShift: 0.5, poolYShift: 0, isRear: false)
            }
            .offset(x: -sway * 2.2, y: ya.startleJump - abs(sway) * 0.6)
            .rotationEffect(.degrees(Double(-sway) * 3.4), anchor: UnitPoint(x: 0.5, y: 150.0 / 164.0))
        }
    }

    private func afroHoldupScene(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 4.2)) / 4.2
        let ya = evaluateYank(cycle: c, start: 0.11)
        let bendDown = CGFloat(smooth01(0.08, 0.20, c))
        let standUp = CGFloat(smooth01(0.22, 0.31, c))
        let bendEnv = bendDown * (1.0 - standUp)
        let recoilPop = CGFloat(smooth01(0.29, 0.31, c) * (1.0 - smooth01(0.31, 0.34, c)))
        let afterWaddleEnv = CGFloat(smooth01(0.30, 0.34, c) * (1.0 - smooth01(0.90, 0.95, c)))
        let waddle = CGFloat(sin(((c - 0.31) / 0.15) * .pi * 2.0)) * afterWaddleEnv
        let leftLift = max(0, -waddle)
        let rightLift = max(0, waddle)
        let gunIn = smooth01(0.0, 0.05, c) * (1.0 - smooth01(0.90, 0.96, c))
        let gunShiftX = CGFloat((1.0 - gunIn) * 14.0) - CGFloat(smooth01(0.12, 0.16, c) * (1.0 - smooth01(0.16, 0.22, c)) * 2.5)
        let pullDipY = bendEnv * 3.2 - recoilPop * 1.4
        let backArchOp = smooth01(0.12, 0.16, c) * (1.0 - smooth01(0.23, 0.27, c))
        let pantsYank = CGFloat(smooth01(0.10, 0.20, c) * (1.0 - smooth01(0.95, 0.99, c)))
        let pantsUpOp = (1.0 - smooth01(0.20, 0.23, c)) + smooth01(0.95, 0.99, c)
        let poolOp = smooth01(0.18, 0.21, c) * (1.0 - smooth01(0.92, 0.97, c))
        let poolBounceY = CGFloat((c > 0.18 && c < 0.25) ? sin(((c - 0.18) / 0.07) * .pi) * 2.2 : 0.0)
        let blushOp = smooth01(0.16, 0.22, c) * (1.0 - smooth01(0.90, 0.96, c))
        let exposeOp = smooth01(0.18, 0.24, c) * (1.0 - smooth01(0.90, 0.96, c))
        let f1 = (c > 0.15 && c < 0.29) ? sin(((c - 0.15) / 0.14) * .pi) : ((c > 0.50 && c < 0.65) ? sin(((c - 0.50) / 0.15) * .pi) : 0.0)
        let f2 = (c > 0.28 && c < 0.43) ? sin(((c - 0.28) / 0.15) * .pi) : ((c > 0.64 && c < 0.79) ? sin(((c - 0.64) / 0.15) * .pi) : 0.0)
        let f3 = (c > 0.21 && c < 0.36) ? sin(((c - 0.21) / 0.15) * .pi) : ((c > 0.58 && c < 0.73) ? sin(((c - 0.58) / 0.15) * .pi) : 0.0)
        let bodyX: CGFloat = 0.0
        let handTrembleX = waddle * 1.2
        let handTrembleY = -abs(waddle) * 0.9
        let swL = (t.truncatingRemainder(dividingBy: 1.35)) / 1.35
        let swR = ((t + 0.65).truncatingRemainder(dividingBy: 1.45)) / 1.45

        let torsoSY: CGFloat = 1.0 - bendEnv * 1.60 + recoilPop * 0.04
        let torsoSX: CGFloat = 1.0 + bendEnv * 0.12 - recoilPop * 0.03
        let headX: CGFloat = waddle * 1.0
        let headY: CGFloat = bendEnv * 68.0 - recoilPop * 3.2 - abs(waddle) * 0.5
        let headScale: CGFloat = 1.0 + bendEnv * 0.16 - recoilPop * 0.03
        let headDeg = Double(waddle) * 2.4

        let lShoulder = evalArmKey([
            (0.00, CGPoint(x: 47.2, y: 37.8)), (0.07, CGPoint(x: 47.2, y: 37.8)),
            (0.11, CGPoint(x: 46.0, y: 46.3)), (0.20, CGPoint(x: 42.9, y: 94.8)),
            (0.22, CGPoint(x: 42.7, y: 96.0)), (0.31, CGPoint(x: 48.0, y: 36.4)),
            (0.33, CGPoint(x: 47.2, y: 37.8)), (1.00, CGPoint(x: 47.2, y: 37.8))
        ], at: c)
        let lElbow = evalArmKey([
            (0.00, CGPoint(x: 34.4, y: 46.8)), (0.07, CGPoint(x: 34.4, y: 46.8)),
            (0.11, CGPoint(x: 37.0, y: 60.2)), (0.20, CGPoint(x: 43.8, y: 110.4)),
            (0.22, CGPoint(x: 43.6, y: 111.6)), (0.31, CGPoint(x: 34.8, y: 44.6)),
            (0.33, CGPoint(x: 34.4, y: 46.8)), (1.00, CGPoint(x: 34.4, y: 46.8))
        ], at: c)
        let lWrist = evalArmKey([
            (0.00, CGPoint(x: 35.9, y: 29.2)), (0.07, CGPoint(x: 35.9, y: 29.2)),
            (0.11, CGPoint(x: 42.2, y: 76.8)), (0.20, CGPoint(x: 40.5, y: 127.8)),
            (0.22, CGPoint(x: 40.3, y: 129.0)), (0.31, CGPoint(x: 36.5, y: 27.4)),
            (0.33, CGPoint(x: 35.9, y: 29.2)), (1.00, CGPoint(x: 35.9, y: 29.2))
        ], at: c)
        let lPalm = evalArmKey([
            (0.00, CGPoint(x: 36.2, y: 25.4)), (0.07, CGPoint(x: 36.2, y: 25.4)),
            (0.11, CGPoint(x: 43.4, y: 80.4)), (0.20, CGPoint(x: 39.9, y: 131.6)),
            (0.22, CGPoint(x: 39.7, y: 132.8)), (0.31, CGPoint(x: 36.8, y: 23.6)),
            (0.33, CGPoint(x: 36.2, y: 25.4)), (1.00, CGPoint(x: 36.2, y: 25.4))
        ], at: c)
        let lShoulderT = CGPoint(x: lShoulder.x + handTrembleX * 0.3, y: lShoulder.y + handTrembleY * 0.3)
        let lElbowT = CGPoint(x: lElbow.x + handTrembleX * 0.5, y: lElbow.y + handTrembleY * 0.5)
        let lWristT = CGPoint(x: lWrist.x + handTrembleX, y: lWrist.y + handTrembleY)
        let lPalmT  = CGPoint(x: lPalm.x + handTrembleX, y: lPalm.y + handTrembleY)
        let rShoulderT = CGPoint(x: 120.0 - lShoulder.x + handTrembleX * 0.3, y: lShoulder.y + handTrembleY * 0.3)
        let rElbowT = CGPoint(x: 120.0 - lElbow.x + handTrembleX * 0.5, y: lElbow.y + handTrembleY * 0.5)
        let rWristT = CGPoint(x: 120.0 - lWrist.x + handTrembleX, y: lWrist.y + handTrembleY)
        let rPalmT  = CGPoint(x: 120.0 - lPalm.x + handTrembleX,  y: lPalm.y + handTrembleY)
        let handUp = (1.0 - smooth01(0.07, 0.11, c)) + smooth01(0.24, 0.30, c)
        let frontPants = fittedPantsPath(isRear: false)
        let hBraJiggle = -abs(waddle) * 1.2 + bendEnv * 1.0 - recoilPop * 2.4

        return ZStack {
            yankStreaksView(ya)
                .offset(x: bodyX)

            ZStack {
                // Lower body (hips, thighs, legs) stays planted while upper torso folds 115 deg forward
                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 50.4, y: 67.5))
                        p.addCurve(to: CGPoint(x: 38.0, y: 87.0), control1: CGPoint(x: 45.2, y: 73.6), control2: CGPoint(x: 38.0, y: 79.4))
                        p.addCurve(to: CGPoint(x: 45.6, y: 115.0), control1: CGPoint(x: 38.0, y: 97.0), control2: CGPoint(x: 41.4, y: 106.4))
                        p.move(to: CGPoint(x: 69.6, y: 67.5))
                        p.addCurve(to: CGPoint(x: 82.0, y: 87.0), control1: CGPoint(x: 74.8, y: 73.6), control2: CGPoint(x: 82.0, y: 79.4))
                        p.addCurve(to: CGPoint(x: 74.4, y: 115.0), control1: CGPoint(x: 82.0, y: 97.0), control2: CGPoint(x: 78.6, y: 106.4))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))

                    Path { p in
                        p.move(to: CGPoint(x: 50.5, y: 79.2)); p.addCurve(to: CGPoint(x: 58.2, y: 91.2), control1: CGPoint(x: 53.4, y: 83.4), control2: CGPoint(x: 55.8, y: 87.4))
                        p.move(to: CGPoint(x: 69.5, y: 79.2)); p.addCurve(to: CGPoint(x: 61.8, y: 91.2), control1: CGPoint(x: 66.6, y: 83.4), control2: CGPoint(x: 64.2, y: 87.4))
                        p.move(to: CGPoint(x: 58.2, y: 91.2)); p.addQuadCurve(to: CGPoint(x: 61.8, y: 91.2), control: CGPoint(x: 60, y: 93.0))
                        p.move(to: CGPoint(x: 58.2, y: 91.2)); p.addCurve(to: CGPoint(x: 55.2, y: 115.0), control1: CGPoint(x: 56.2, y: 100.4), control2: CGPoint(x: 55.4, y: 108.4))
                        p.move(to: CGPoint(x: 61.8, y: 91.2)); p.addCurve(to: CGPoint(x: 64.8, y: 115.0), control1: CGPoint(x: 63.8, y: 100.4), control2: CGPoint(x: 64.6, y: 108.4))
                    }
                    .stroke(Color(white: 0.90), style: StrokeStyle(lineWidth: 1.85, lineCap: .round))

                    lowerLegView(isLeft: true, kneeY: 115.0, footY: 152.0)
                        .offset(x: leftLift * 0.9 - bendEnv * 0.8, y: -leftLift * 1.8 - bendEnv * 1.4)
                        .rotationEffect(.degrees(Double(-leftLift) * 2.8 + Double(bendEnv) * 2.4), anchor: UnitPoint(x: 51.0 / 120.0, y: 115.0 / 164.0))
                    lowerLegView(isLeft: false, kneeY: 115.0, footY: 152.0)
                        .offset(x: -rightLift * 0.9 + bendEnv * 0.8, y: -rightLift * 1.8 - bendEnv * 1.4)
                        .rotationEffect(.degrees(Double(rightLift) * 2.8 - Double(bendEnv) * 2.4), anchor: UnitPoint(x: 69.0 / 120.0, y: 115.0 / 164.0))
                }
                .compositingGroup().opacity(0.62)

                Path { p in
                    p.move(to: CGPoint(x: 60.0, y: 87.0)); p.addLine(to: CGPoint(x: 60.0, y: 91.2))
                }
                .stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

                ZStack {
                    frontPants.fill(darkFill.opacity(0.94))
                    frontPants.fill(pink.opacity(0.30))
                    frontPants.stroke(pink, style: StrokeStyle(lineWidth: 2.15, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 43.8, y: 77.0))
                        p.addQuadCurve(to: CGPoint(x: 76.2, y: 77.0), control: CGPoint(x: 60.0, y: 80.8))
                    }
                    .stroke(Color.white.opacity(0.80), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 42.8, y: 80.6)); p.addCurve(to: CGPoint(x: 45.2, y: 89.2), control1: CGPoint(x: 47.0, y: 82.4), control2: CGPoint(x: 48.0, y: 86.2))
                        p.move(to: CGPoint(x: 77.2, y: 80.6)); p.addCurve(to: CGPoint(x: 74.8, y: 89.2), control1: CGPoint(x: 73.0, y: 82.4), control2: CGPoint(x: 72.0, y: 86.2))
                        p.move(to: CGPoint(x: 52.0, y: 75.4)); p.addLine(to: CGPoint(x: 52.0, y: 79.0))
                        p.move(to: CGPoint(x: 68.0, y: 75.4)); p.addLine(to: CGPoint(x: 68.0, y: 79.0))
                        p.move(to: CGPoint(x: 60.0, y: 81.2)); p.addLine(to: CGPoint(x: 60.0, y: 89.4))
                    }
                    .stroke(Color.white.opacity(0.48), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
                    Circle().fill(Color.white).frame(width: 2.9, height: 2.9).position(x: 60, y: 79.2)
                }
                .frame(width: 120, height: 164)
                .scaleEffect(x: 1.0 - pantsYank * 0.12, y: 1.0 - pantsYank * 0.76, anchor: UnitPoint(x: 0.5, y: 144.0 / 164.0))
                .offset(y: pantsYank * 12.0)
                .opacity(pantsUpOp)

                snugPooledPantsView(yTop: 137.8, showButton: true)
                    .offset(x: -waddle * 1.5, y: poolBounceY - abs(waddle) * 0.9)
                    .rotationEffect(.degrees(Double(-waddle) * 3.2), anchor: UnitPoint(x: 0.5, y: 146.0 / 164.0))
                    .opacity(poolOp)

                // Arched back contour visible during deep 115-deg forward fold
                ZStack {
                    let backArch = Path { p in
                        p.move(to: CGPoint(x: 46.5, y: 72.5))
                        p.addCurve(to: CGPoint(x: 73.5, y: 72.5), control1: CGPoint(x: 46.5, y: 64.5), control2: CGPoint(x: 73.5, y: 64.5))
                        p.addCurve(to: CGPoint(x: 72.8, y: 97.5), control1: CGPoint(x: 76.0, y: 80.5), control2: CGPoint(x: 76.5, y: 91.5))
                        p.addQuadCurve(to: CGPoint(x: 47.2, y: 97.5), control: CGPoint(x: 60.0, y: 100.5))
                        p.addCurve(to: CGPoint(x: 46.5, y: 72.5), control1: CGPoint(x: 43.5, y: 91.5), control2: CGPoint(x: 44.0, y: 80.5))
                        p.closeSubpath()
                    }
                    backArch.fill(darkFill.opacity(0.94))
                    backArch.stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 52.5, y: 72.5)); p.addQuadCurve(to: CGPoint(x: 67.5, y: 72.5), control: CGPoint(x: 60.0, y: 76.0))
                        p.move(to: CGPoint(x: 60.0, y: 74.0)); p.addLine(to: CGPoint(x: 60.0, y: 88.0))
                    }
                    .stroke(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
                }
                .opacity(backArchOp)

                // Hinged torso & bra folding directly over the waist crease (60, 72)
                ZStack {
                    ZStack {
                        Path { p in
                            p.move(to: CGPoint(x: 57.2, y: 31.6))
                            p.addCurve(to: CGPoint(x: 47.0, y: 36.2), control1: CGPoint(x: 55.2, y: 34.4), control2: CGPoint(x: 51.6, y: 35.6))
                            p.addLine(to: CGPoint(x: 47.0, y: 43.2))
                            p.addCurve(to: CGPoint(x: 50.4, y: 69.5), control1: CGPoint(x: 47.8, y: 51.6), control2: CGPoint(x: 50.6, y: 60.2))
                            p.addQuadCurve(to: CGPoint(x: 69.6, y: 69.5), control: CGPoint(x: 60.0, y: 72.5))
                            p.addCurve(to: CGPoint(x: 73.0, y: 43.2), control1: CGPoint(x: 69.4, y: 60.2), control2: CGPoint(x: 72.2, y: 51.6))
                            p.addLine(to: CGPoint(x: 73.0, y: 36.2))
                            p.addCurve(to: CGPoint(x: 62.8, y: 31.6), control1: CGPoint(x: 68.4, y: 35.6), control2: CGPoint(x: 64.8, y: 34.4))
                            p.closeSubpath()
                        }
                        .fill(darkFill.opacity(0.92))

                        Path { p in
                            p.move(to: CGPoint(x: 57.2, y: 31.6))
                            p.addCurve(to: CGPoint(x: 47.0, y: 36.2), control1: CGPoint(x: 55.2, y: 34.4), control2: CGPoint(x: 51.6, y: 35.6))
                            p.move(to: CGPoint(x: 47.0, y: 43.2))
                            p.addCurve(to: CGPoint(x: 50.4, y: 69.5), control1: CGPoint(x: 47.8, y: 51.6), control2: CGPoint(x: 50.6, y: 60.2))
                            p.move(to: CGPoint(x: 62.8, y: 31.6))
                            p.addCurve(to: CGPoint(x: 73.0, y: 36.2), control1: CGPoint(x: 64.8, y: 34.4), control2: CGPoint(x: 68.4, y: 35.6))
                            p.move(to: CGPoint(x: 73.0, y: 43.2))
                            p.addCurve(to: CGPoint(x: 69.6, y: 69.5), control1: CGPoint(x: 72.2, y: 51.6), control2: CGPoint(x: 69.4, y: 60.2))
                        }
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))

                        Circle().fill(Color.white).frame(width: 2.3, height: 2.3).position(x: 60, y: 69.8)
                    }
                    .compositingGroup().opacity(0.62)

                    skimpyBraView(yShift: 0)
                        .scaleEffect(x: 1.0 - hBraJiggle * 0.022, y: 1.0 + hBraJiggle * 0.032, anchor: UnitPoint(x: 0.5, y: 50.0 / 164.0))
                        .offset(x: -waddle * 1.0, y: hBraJiggle)
                }
                .scaleEffect(x: torsoSX, y: torsoSY, anchor: UnitPoint(x: 0.5, y: 72.0 / 164.0))
                .offset(x: -bendEnv * 0.8 + recoilPop * 0.6 + waddle * 0.7, y: bendEnv * 4.0 - recoilPop * 2.4 - abs(waddle) * 0.4)
                .rotationEffect(.degrees(Double(-bendEnv * 3.1 + recoilPop * 2.2) + Double(waddle) * 2.0), anchor: UnitPoint(x: 0.5, y: 72.0 / 164.0))

                // Un-squashed Head, Afro, Earrings, Blush & Sweat tracking the 3D forward fold arc
                ZStack {
                    ZStack {
                        let afroOuter = Path { p in
                            p.move(to: CGPoint(x: 49.5, y: 27.5))
                            p.addCurve(to: CGPoint(x: 42.5, y: 20.5), control1: CGPoint(x: 43.2, y: 27.4), control2: CGPoint(x: 40.5, y: 24.0))
                            p.addCurve(to: CGPoint(x: 46.8, y: 11.4), control1: CGPoint(x: 40.2, y: 16.2), control2: CGPoint(x: 42.6, y: 12.2))
                            p.addCurve(to: CGPoint(x: 56.2, y: 7.4), control1: CGPoint(x: 48.2, y: 8.0), control2: CGPoint(x: 52.4, y: 6.4))
                            p.addCurve(to: CGPoint(x: 66.2, y: 8.6), control1: CGPoint(x: 59.8, y: 5.8), control2: CGPoint(x: 64.0, y: 6.4))
                            p.addCurve(to: CGPoint(x: 75.2, y: 14.4), control1: CGPoint(x: 70.6, y: 7.8), control2: CGPoint(x: 74.6, y: 10.6))
                            p.addCurve(to: CGPoint(x: 76.8, y: 23.6), control1: CGPoint(x: 78.6, y: 17.0), control2: CGPoint(x: 79.2, y: 21.0))
                            p.addCurve(to: CGPoint(x: 70.5, y: 28.0), control1: CGPoint(x: 77.0, y: 26.8), control2: CGPoint(x: 74.0, y: 28.4))
                            p.closeSubpath()
                        }
                        ZStack {
                            afroOuter.fill(darkFill.opacity(0.92))
                            afroOuter.stroke(Color.white, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))
                            Path { p in
                                p.move(to: CGPoint(x: 47.0, y: 16.2)); p.addQuadCurve(to: CGPoint(x: 52.0, y: 13.4), control: CGPoint(x: 48.2, y: 12.6))
                                p.move(to: CGPoint(x: 57.5, y: 11.2)); p.addQuadCurve(to: CGPoint(x: 63.5, y: 11.6), control: CGPoint(x: 60.5, y: 9.0))
                                p.move(to: CGPoint(x: 68.5, y: 14.2)); p.addQuadCurve(to: CGPoint(x: 73.0, y: 17.6), control: CGPoint(x: 72.2, y: 14.0))
                                p.move(to: CGPoint(x: 45.2, y: 22.0)); p.addQuadCurve(to: CGPoint(x: 48.2, y: 24.4), control: CGPoint(x: 45.0, y: 24.4))
                                p.move(to: CGPoint(x: 74.0, y: 22.0)); p.addQuadCurve(to: CGPoint(x: 71.2, y: 24.4), control: CGPoint(x: 74.2, y: 24.4))
                            }
                            .stroke(Color(white: 0.85), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
                        }
                        .scaleEffect(x: 1.0 + bendEnv * 0.05 - recoilPop * 0.06 + abs(waddle) * 0.03, y: 1.0 - bendEnv * 0.04 + recoilPop * 0.08 - abs(waddle) * 0.03, anchor: UnitPoint(x: 0.5, y: 23.0 / 164.0))
                        .rotationEffect(.degrees(Double(waddle) * 3.8 - Double(bendEnv) * 3.0 + Double(recoilPop) * 4.0), anchor: UnitPoint(x: 0.5, y: 23.0 / 164.0))

                        Ellipse().fill(darkFill.opacity(0.90)).overlay(Ellipse().stroke(Color.white, lineWidth: 1.9))
                            .frame(width: 10.8, height: 13.8).position(x: 60, y: 24.8)
                    }
                    .compositingGroup().opacity(0.62)

                    Circle().stroke(pink, lineWidth: 1.2).frame(width: 4.4, height: 4.4).position(x: 53.2, y: 28.2)
                    Circle().stroke(pink, lineWidth: 1.2).frame(width: 4.4, height: 4.4).position(x: 66.8, y: 28.2)
                    cheekBlushView(y: 26.2, opacity: blushOp)
                    Ellipse().fill(pink).frame(width: 2.9, height: 3.6).position(x: 60.0, y: 28.8).opacity(exposeOp)
                    Circle().fill(pink).frame(width: 2.4, height: 3.2)
                        .position(x: 49.5 - CGFloat(swL * 6.0), y: 18.5 + CGFloat(swL * 10.0)).opacity(sin(swL * .pi))
                    Circle().fill(Color.white).frame(width: 2.0, height: 2.8)
                        .position(x: 70.5 + CGFloat(swR * 6.0), y: 19.2 + CGFloat(swR * 10.0)).opacity(sin(swR * .pi))
                }
                .scaleEffect(headScale, anchor: UnitPoint(x: 0.5, y: 24.8 / 164.0))
                .rotationEffect(.degrees(headDeg), anchor: UnitPoint(x: 0.5, y: 24.8 / 164.0))
                .offset(x: headX, y: headY)

                // Shoulder-locked sculpted 2-segment arms reaching smoothly all the way to her ankles
                ZStack {
                    sculptedArmView(isLeft: true, shoulder: lShoulderT, elbow: lElbowT, wrist: lWristT, palm: lPalmT, handUp: handUp)
                    sculptedArmView(isLeft: false, shoulder: rShoulderT, elbow: rElbowT, wrist: rWristT, palm: rPalmT, handUp: handUp)
                }
                .compositingGroup().opacity(0.62)
            }
            .offset(x: bodyX + waddle * 3.0 - bendEnv * 0.8, y: pullDipY - abs(waddle) * 0.85)
            .rotationEffect(.degrees(Double(waddle) * 4.4 - Double(bendEnv) * 1.2), anchor: UnitPoint(x: 0.5, y: 148.0 / 164.0))

            Path { p in p.move(to: CGPoint(x: 97, y: 45)); p.addLine(to: CGPoint(x: 82, y: 45)) }
                .stroke(pink.opacity(0.68 * gunIn), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3, 3]))

            ZStack {
                let gunBody = Path { p in
                    p.move(to: CGPoint(x: 93, y: 42)); p.addLine(to: CGPoint(x: 114, y: 42))
                    p.addLine(to: CGPoint(x: 114, y: 48.5)); p.addLine(to: CGPoint(x: 108.5, y: 48.5))
                    p.addLine(to: CGPoint(x: 111.5, y: 58)); p.addLine(to: CGPoint(x: 105.5, y: 58))
                    p.addLine(to: CGPoint(x: 103.0, y: 48.5)); p.addLine(to: CGPoint(x: 93, y: 48.5))
                    p.closeSubpath()
                }
                gunBody.fill(darkFill)
                gunBody.stroke(pink, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 95, y: 44.5)); p.addLine(to: CGPoint(x: 110, y: 44.5))
                    p.move(to: CGPoint(x: 100.5, y: 48.5)); p.addQuadCurve(to: CGPoint(x: 104.5, y: 52.5), control: CGPoint(x: 100.5, y: 52.5))
                }
                .stroke(Color.white.opacity(0.75), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
                RoundedRectangle(cornerRadius: 2.2).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 2.2).stroke(Color.white.opacity(0.85), lineWidth: 1.35))
                    .frame(width: 11, height: 8.5).position(x: 113.5, y: 53.0)
            }
            .offset(x: gunShiftX + 5.0)
            .opacity(0.3 + 0.7 * gunIn)

            Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .position(x: 24, y: 88).scaleEffect(0.3 + 0.85 * f1).opacity(f1)
            Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(pink)
                .position(x: 96, y: 92).scaleEffect(0.3 + 0.85 * f2).opacity(f2)
            Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                .position(x: 18, y: 42).scaleEffect(0.3 + 0.8 * f3).opacity(f3)
        }
    }
    private func fullBleedCityBlockBackdrop(t: Double) -> some View {
        let stars: [(CGFloat, CGFloat)] = [
            (114.0, 22.0), (136.0, 36.0), (196.0, 18.0),
            (212.0, 40.0), (64.0, 24.0), (268.0, 26.0)
        ]
        let winSpecs: [(CGFloat, CGFloat)] = [
            (17.0, 77.0), (51.0, 93.0), (82.5, 106.5),
            (17.0, 123.0), (51.0, 137.0), (82.5, 148.5),
            (303.0, 77.0), (269.0, 93.0), (237.5, 106.5),
            (303.0, 123.0), (269.0, 137.0), (237.5, 148.5)
        ]
        return ZStack {
            LinearGradient(
                colors: [
                    Color(red: 11.0 / 255.0, green: 10.0 / 255.0, blue: 20.0 / 255.0),
                    Color(red: 19.0 / 255.0, green: 14.0 / 255.0, blue: 29.0 / 255.0),
                    Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 15.0 / 255.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            ForEach(0..<stars.count, id: \.self) { idx in
                Circle().fill(Color.white.opacity(0.48))
                    .frame(width: 2.0, height: 2.0)
                    .position(x: stars[idx].0, y: stars[idx].1)
            }
            ZStack {
                Circle()
                    .fill(pink.opacity(0.32))
                    .overlay(Circle().stroke(pink.opacity(0.82), lineWidth: 1.1))
                    .frame(width: 14, height: 14)
                    .position(x: 180, y: 26)
                Circle()
                    .fill(Color(red: 13.0 / 255.0, green: 11.0 / 255.0, blue: 22.0 / 255.0))
                    .frame(width: 12, height: 12)
                    .position(x: 184, y: 23)
            }

            Path { p in
                p.move(to: CGPoint(x: 98, y: 94)); p.addLine(to: CGPoint(x: 98, y: 62)); p.addLine(to: CGPoint(x: 114, y: 62))
                p.addLine(to: CGPoint(x: 114, y: 54)); p.addLine(to: CGPoint(x: 132, y: 54)); p.addLine(to: CGPoint(x: 132, y: 70))
                p.addLine(to: CGPoint(x: 146, y: 70)); p.addLine(to: CGPoint(x: 146, y: 48)); p.addLine(to: CGPoint(x: 168, y: 48))
                p.addLine(to: CGPoint(x: 168, y: 66)); p.addLine(to: CGPoint(x: 184, y: 66)); p.addLine(to: CGPoint(x: 184, y: 56))
                p.addLine(to: CGPoint(x: 204, y: 56)); p.addLine(to: CGPoint(x: 204, y: 68)); p.addLine(to: CGPoint(x: 222, y: 68))
                p.addLine(to: CGPoint(x: 222, y: 94)); p.closeSubpath()
            }
            .fill(Color(red: 19.0 / 255.0, green: 16.0 / 255.0, blue: 29.0 / 255.0))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 157, y: 38)); p.addLine(to: CGPoint(x: 157, y: 48))
                }.stroke(Color.white.opacity(0.32), lineWidth: 1.0)
            )
            Circle().fill(pink).frame(width: 3.0, height: 3.0).position(x: 157, y: 37)

            Path { p in
                p.move(to: CGPoint(x: 145, y: 84.8)); p.addLine(to: CGPoint(x: 167, y: 84.8))
                p.addLine(to: CGPoint(x: 226, y: 242)); p.addLine(to: CGPoint(x: 86, y: 242)); p.closeSubpath()
            }
            .fill(pink.opacity(0.09 + 0.03 * (0.5 + 0.5 * sin(t * 2.4))))
            Path { p in
                p.move(to: CGPoint(x: 100, y: 84)); p.addLine(to: CGPoint(x: 132, y: 84))
                p.addLine(to: CGPoint(x: 144, y: 82)); p.addLine(to: CGPoint(x: 176, y: 82))
            }
            .stroke(Color.white.opacity(0.36), lineWidth: 1.4)
            Capsule().fill(pink.opacity(0.88)).frame(width: 22, height: 3.8).position(x: 156, y: 82.8)

            Path { p in
                p.move(to: CGPoint(x: 0, y: 38)); p.addLine(to: CGPoint(x: 100, y: 88))
                p.addLine(to: CGPoint(x: 100, y: 227)); p.addLine(to: CGPoint(x: 0, y: 245)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 38)); p.addLine(to: CGPoint(x: 220, y: 88))
                p.addLine(to: CGPoint(x: 220, y: 227)); p.addLine(to: CGPoint(x: 320, y: 245)); p.closeSubpath()
            }
            .fill(Color(red: 17.0 / 255.0, green: 14.0 / 255.0, blue: 26.0 / 255.0))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 38)); p.addLine(to: CGPoint(x: 100, y: 88)); p.addLine(to: CGPoint(x: 100, y: 227)); p.addLine(to: CGPoint(x: 0, y: 245))
                    p.move(to: CGPoint(x: 320, y: 38)); p.addLine(to: CGPoint(x: 220, y: 88)); p.addLine(to: CGPoint(x: 220, y: 227)); p.addLine(to: CGPoint(x: 320, y: 245))
                    p.move(to: CGPoint(x: 6, y: 104)); p.addLine(to: CGPoint(x: 62, y: 114))
                    p.move(to: CGPoint(x: 6, y: 148)); p.addLine(to: CGPoint(x: 62, y: 156))
                    p.move(to: CGPoint(x: 16, y: 106)); p.addLine(to: CGPoint(x: 48, y: 152))
                    p.move(to: CGPoint(x: 314, y: 104)); p.addLine(to: CGPoint(x: 258, y: 114))
                    p.move(to: CGPoint(x: 314, y: 148)); p.addLine(to: CGPoint(x: 258, y: 156))
                    p.move(to: CGPoint(x: 304, y: 106)); p.addLine(to: CGPoint(x: 272, y: 152))
                }.stroke(Color.white.opacity(0.24), lineWidth: 1.15)
            )

            ForEach(0..<winSpecs.count, id: \.self) { idx in
                ZStack {
                    RoundedRectangle(cornerRadius: 1.4)
                        .fill(pink.opacity(0.18))
                        .overlay(RoundedRectangle(cornerRadius: 1.4).stroke(pink.opacity(0.64), lineWidth: 0.95))
                        .frame(width: 13.5, height: 17.5)
                    Circle().fill(darkFill).overlay(Circle().stroke(Color.white.opacity(0.70), lineWidth: 0.9))
                        .frame(width: 4.8, height: 4.8).offset(y: 2.0)
                }
                .position(x: winSpecs[idx].0, y: winSpecs[idx].1)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 1.8)
                    .fill(Color(red: 18.0 / 255.0, green: 12.0 / 255.0, blue: 24.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 1.8).stroke(pink.opacity(0.85), lineWidth: 1.05))
                    .frame(width: 22, height: 11)
                Text("24H").font(.system(size: 6.0, weight: .black, design: .rounded)).foregroundStyle(pink)
            }
            .position(x: 239, y: 175.5)

            Path { p in
                p.move(to: CGPoint(x: 100, y: 227)); p.addLine(to: CGPoint(x: 0, y: 245))
                p.addLine(to: CGPoint(x: 0, y: 320)); p.addLine(to: CGPoint(x: 320, y: 320))
                p.addLine(to: CGPoint(x: 320, y: 245)); p.addLine(to: CGPoint(x: 220, y: 227)); p.closeSubpath()
            }
            .fill(Color(red: 10.0 / 255.0, green: 10.0 / 255.0, blue: 15.0 / 255.0))

            Path { p in
                p.move(to: CGPoint(x: 100, y: 227)); p.addLine(to: CGPoint(x: 0, y: 245))
                p.move(to: CGPoint(x: 220, y: 227)); p.addLine(to: CGPoint(x: 320, y: 245))
                p.move(to: CGPoint(x: 120, y: 227)); p.addLine(to: CGPoint(x: 30, y: 320))
                p.move(to: CGPoint(x: 200, y: 227)); p.addLine(to: CGPoint(x: 290, y: 320))
                p.move(to: CGPoint(x: 0, y: 256)); p.addLine(to: CGPoint(x: 320, y: 256))
            }
            .stroke(Color.white.opacity(0.18), lineWidth: 1.05)

            Path { p in
                p.move(to: CGPoint(x: 160, y: 246)); p.addLine(to: CGPoint(x: 160, y: 264))
                p.move(to: CGPoint(x: 160, y: 274)); p.addLine(to: CGPoint(x: 160, y: 296))
                p.move(to: CGPoint(x: 160, y: 306)); p.addLine(to: CGPoint(x: 160, y: 320))
            }
            .stroke(pink.opacity(0.52), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        }
    }
    private func fullBleedStreetAvenueBackdrop(t: Double) -> some View {
        let stars: [(CGFloat, CGFloat)] = [(118, 18), (148, 28), (192, 20), (218, 34)]
        return ZStack {
            LinearGradient(
                colors: [
                    Color(red: 14.0 / 255.0, green: 12.0 / 255.0, blue: 22.0 / 255.0),
                    Color(red: 19.0 / 255.0, green: 14.0 / 255.0, blue: 28.0 / 255.0),
                    Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 17.0 / 255.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            ForEach(0..<stars.count, id: \.self) { idx in
                Circle().fill(Color.white.opacity(0.48)).frame(width: 2.0, height: 2.0)
                    .position(x: stars[idx].0, y: stars[idx].1)
            }

            Path { p in
                p.move(to: CGPoint(x: 98, y: 92)); p.addLine(to: CGPoint(x: 98, y: 62)); p.addLine(to: CGPoint(x: 118, y: 62))
                p.addLine(to: CGPoint(x: 118, y: 52)); p.addLine(to: CGPoint(x: 142, y: 52)); p.addLine(to: CGPoint(x: 142, y: 66))
                p.addLine(to: CGPoint(x: 178, y: 66)); p.addLine(to: CGPoint(x: 178, y: 50)); p.addLine(to: CGPoint(x: 202, y: 50))
                p.addLine(to: CGPoint(x: 202, y: 64)); p.addLine(to: CGPoint(x: 222, y: 64)); p.addLine(to: CGPoint(x: 222, y: 92)); p.closeSubpath()
            }
            .fill(Color(red: 20.0 / 255.0, green: 17.0 / 255.0, blue: 31.0 / 255.0))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 100, y: 78)); p.addLine(to: CGPoint(x: 136, y: 78))
                    p.addLine(to: CGPoint(x: 146, y: 76)); p.addLine(to: CGPoint(x: 174, y: 76))
                }.stroke(Color.white.opacity(0.36), lineWidth: 1.4)
            )
            Path { p in
                p.move(to: CGPoint(x: 147, y: 78.8)); p.addLine(to: CGPoint(x: 173, y: 78.8))
                p.addLine(to: CGPoint(x: 228, y: 240)); p.addLine(to: CGPoint(x: 92, y: 240)); p.closeSubpath()
            }
            .fill(pink.opacity(0.10 + 0.03 * (0.5 + 0.5 * sin(t * 2.2))))
            Capsule().fill(pink.opacity(0.88)).frame(width: 26, height: 3.8).position(x: 160, y: 76.9)

            Path { p in
                p.move(to: CGPoint(x: 0, y: 44)); p.addLine(to: CGPoint(x: 100, y: 90)); p.addLine(to: CGPoint(x: 100, y: 226)); p.addLine(to: CGPoint(x: 0, y: 246)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 44)); p.addLine(to: CGPoint(x: 220, y: 90)); p.addLine(to: CGPoint(x: 220, y: 226)); p.addLine(to: CGPoint(x: 320, y: 246)); p.closeSubpath()
            }
            .fill(Color(red: 18.0 / 255.0, green: 15.0 / 255.0, blue: 28.0 / 255.0))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 44)); p.addLine(to: CGPoint(x: 100, y: 90)); p.addLine(to: CGPoint(x: 100, y: 226)); p.addLine(to: CGPoint(x: 0, y: 246))
                    p.move(to: CGPoint(x: 320, y: 44)); p.addLine(to: CGPoint(x: 220, y: 90)); p.addLine(to: CGPoint(x: 220, y: 226)); p.addLine(to: CGPoint(x: 320, y: 246))
                }.stroke(Color.white.opacity(0.26), lineWidth: 1.2)
            )

            Path { p in
                p.move(to: CGPoint(x: 0, y: 112)); p.addLine(to: CGPoint(x: 94, y: 128)); p.addLine(to: CGPoint(x: 86, y: 142)); p.addLine(to: CGPoint(x: 0, y: 130)); p.closeSubpath()
                p.move(to: CGPoint(x: 320, y: 112)); p.addLine(to: CGPoint(x: 226, y: 128)); p.addLine(to: CGPoint(x: 234, y: 142)); p.addLine(to: CGPoint(x: 320, y: 130)); p.closeSubpath()
            }
            .fill(pink.opacity(0.22))
            .overlay(
                Path { p in
                    p.move(to: CGPoint(x: 0, y: 112)); p.addLine(to: CGPoint(x: 94, y: 128)); p.addLine(to: CGPoint(x: 86, y: 142)); p.addLine(to: CGPoint(x: 0, y: 130))
                    p.move(to: CGPoint(x: 320, y: 112)); p.addLine(to: CGPoint(x: 226, y: 128)); p.addLine(to: CGPoint(x: 234, y: 142)); p.addLine(to: CGPoint(x: 320, y: 130))
                }.stroke(pink, lineWidth: 1.25)
            )

            ZStack {
                RoundedRectangle(cornerRadius: 2.0)
                    .fill(Color(red: 18.0 / 255.0, green: 12.0 / 255.0, blue: 24.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2.0).stroke(pink, lineWidth: 1.15))
                    .frame(width: 32, height: 12)
                Text("CAFE").font(.system(size: 6.2, weight: .black, design: .rounded)).tracking(0.8).foregroundStyle(pink)
            }
            .position(x: 250, y: 102)

            Path { p in
                p.move(to: CGPoint(x: 100, y: 226)); p.addLine(to: CGPoint(x: 0, y: 246))
                p.addLine(to: CGPoint(x: 0, y: 320)); p.addLine(to: CGPoint(x: 320, y: 320))
                p.addLine(to: CGPoint(x: 320, y: 246)); p.addLine(to: CGPoint(x: 220, y: 226)); p.closeSubpath()
            }
            .fill(Color(red: 11.0 / 255.0, green: 11.0 / 255.0, blue: 17.0 / 255.0))

            Path { p in
                for (x1, x2) in [(100.0, 0.0), (220.0, 320.0), (122.0, 22.0), (142.0, 88.0), (178.0, 232.0), (198.0, 298.0)] {
                    p.move(to: CGPoint(x: x1, y: 226)); p.addLine(to: CGPoint(x: x2, y: 320))
                }
                for fy in [250.0, 276.0, 302.0] {
                    p.move(to: CGPoint(x: 0, y: fy)); p.addLine(to: CGPoint(x: 320, y: fy))
                }
            }
            .stroke(Color.white.opacity(0.16), lineWidth: 1.0)

            ForEach(0..<2, id: \.self) { idx in
                let p = ((t / 0.90) + Double(idx) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let y = CGFloat(238.0 + p * 66.0)
                let hw = CGFloat(54.0 + p * 48.0)
                let op = min(1.0, p * 4.0) * min(1.0, (1.0 - p) * 4.0) * 0.58
                Path { path in path.move(to: CGPoint(x: 160 - hw, y: y)); path.addLine(to: CGPoint(x: 160 + hw, y: y)) }
                    .stroke(idx == 0 ? pink.opacity(op) : Color.white.opacity(op * 0.7), lineWidth: 1.2)
            }
        }
    }

    private func streetAvenueWatchers(t: Double) -> some View {
        let bobL = CGFloat(-abs(sin(t * 11.2))) * 2.0
        let bobR = CGFloat(-abs(sin(t * 10.6 + 1.1))) * 2.0
        let recOn = sin(t * 7.0) > 0
        let ha1 = (t.truncatingRemainder(dividingBy: 1.35)) / 1.35
        let ha2 = ((t + 0.68).truncatingRemainder(dividingBy: 1.35)) / 1.35
        let f1p = (t.truncatingRemainder(dividingBy: 1.55)) / 1.55
        let f2p = ((t + 0.78).truncatingRemainder(dividingBy: 1.75)) / 1.75
        let f1 = (f1p > 0.14 && f1p < 0.34) ? sin(((f1p - 0.14) / 0.20) * .pi) : 0.0
        let f2 = (f2p > 0.14 && f2p < 0.34) ? sin(((f2p - 0.14) / 0.20) * .pi) : 0.0
        let f = Color(red: 13.0 / 255.0, green: 11.0 / 255.0, blue: 21.0 / 255.0)

        return ZStack {
            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.74), lineWidth: 1.2))
                    .frame(width: 9.2, height: 9.2).position(x: 101, y: 150)
                Path { p in p.move(to: CGPoint(x: 97, y: 147)); p.addLine(to: CGPoint(x: 107, y: 148)); p.addLine(to: CGPoint(x: 103, y: 150)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 93, y: 158)); p.addQuadCurve(to: CGPoint(x: 109, y: 158), control: CGPoint(x: 101, y: 154))
                    p.addLine(to: CGPoint(x: 111, y: 190)); p.addLine(to: CGPoint(x: 108, y: 228)); p.addLine(to: CGPoint(x: 103, y: 228))
                    p.addLine(to: CGPoint(x: 101, y: 198)); p.addLine(to: CGPoint(x: 98, y: 228)); p.addLine(to: CGPoint(x: 93, y: 228))
                    p.addLine(to: CGPoint(x: 91, y: 190)); p.closeSubpath()
                }
                .fill(f)
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 93, y: 158)); p.addQuadCurve(to: CGPoint(x: 109, y: 158), control: CGPoint(x: 101, y: 154))
                        p.addLine(to: CGPoint(x: 111, y: 190)); p.addLine(to: CGPoint(x: 108, y: 228))
                        p.move(to: CGPoint(x: 93, y: 158)); p.addLine(to: CGPoint(x: 91, y: 190)); p.addLine(to: CGPoint(x: 93, y: 228))
                    }.stroke(Color.white.opacity(0.66), lineWidth: 1.2)
                )
                Path { p in p.move(to: CGPoint(x: 108, y: 162)); p.addLine(to: CGPoint(x: 116, y: 164)); p.addLine(to: CGPoint(x: 121, y: 154)) }
                    .stroke(Color.white.opacity(0.76), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 122.0, y: 151.5, tilt: 14, recOn: recOn, w: 4.2, h: 6.8)
            }
            .opacity(0.82).offset(y: bobL)

            ZStack {
                Circle().fill(f).overlay(Circle().stroke(Color.white.opacity(0.74), lineWidth: 1.2))
                    .frame(width: 9.2, height: 9.2).position(x: 219, y: 152)
                Path { p in p.move(to: CGPoint(x: 223, y: 151)); p.addQuadCurve(to: CGPoint(x: 226, y: 161), control: CGPoint(x: 228, y: 154)) }
                    .stroke(Color.white.opacity(0.54), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 211, y: 160)); p.addQuadCurve(to: CGPoint(x: 227, y: 160), control: CGPoint(x: 219, y: 156))
                    p.addLine(to: CGPoint(x: 229, y: 192)); p.addLine(to: CGPoint(x: 226, y: 228)); p.addLine(to: CGPoint(x: 221, y: 228))
                    p.addLine(to: CGPoint(x: 219, y: 198)); p.addLine(to: CGPoint(x: 216, y: 228)); p.addLine(to: CGPoint(x: 211, y: 228))
                    p.addLine(to: CGPoint(x: 209, y: 192)); p.closeSubpath()
                }
                .fill(f)
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 211, y: 160)); p.addQuadCurve(to: CGPoint(x: 227, y: 160), control: CGPoint(x: 219, y: 156))
                        p.addLine(to: CGPoint(x: 229, y: 192)); p.addLine(to: CGPoint(x: 226, y: 228))
                        p.move(to: CGPoint(x: 211, y: 160)); p.addLine(to: CGPoint(x: 209, y: 192)); p.addLine(to: CGPoint(x: 211, y: 228))
                    }.stroke(Color.white.opacity(0.66), lineWidth: 1.2)
                )
                Path { p in p.move(to: CGPoint(x: 212, y: 164)); p.addLine(to: CGPoint(x: 204, y: 166)); p.addLine(to: CGPoint(x: 199, y: 156)) }
                    .stroke(Color.white.opacity(0.76), style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
                watcherPhone(x: 198.0, y: 153.5, tilt: -14, recOn: recOn, w: 4.2, h: 6.8)
            }
            .opacity(0.82).offset(y: bobR)

            Text("HA").font(.system(size: 6.8, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 108, y: 138 - CGFloat(ha1 * 11.0)).opacity(sin(ha1 * .pi))
            Text("HA").font(.system(size: 6.8, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 212, y: 140 - CGFloat(ha2 * 11.0)).opacity(sin(ha2 * .pi))
            Image(systemName: "sparkle").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                .position(x: 122, y: 150).scaleEffect(0.3 + 0.8 * f1).opacity(f1)
            Image(systemName: "sparkle").font(.system(size: 10, weight: .bold)).foregroundStyle(pink)
                .position(x: 198, y: 152).scaleEffect(0.3 + 0.8 * f2).opacity(f2)
        }
    }

    private func streetDressTieScene(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 4.6)) / 4.6
        let resetP = smooth01(0.92, 0.98, c)
        let walkEnv = (1.0 - smooth01(0.13, 0.17, c)) + resetP
        let s1Op = (1.0 - smooth01(0.11, 0.14, c)) + resetP
        let s2Op = smooth01(0.11, 0.13, c) * (1.0 - smooth01(0.15, 0.18, c))
        let s3Op = smooth01(0.15, 0.17, c) * (1.0 - smooth01(0.19, 0.21, c))
        let tiedEnv = smooth01(0.18, 0.21, c) * (1.0 - resetP)
        let midArmEnv = smooth01(0.12, 0.14, c) * (1.0 - smooth01(0.18, 0.21, c))
        let knotEnv = smooth01(0.19, 0.22, c) * (1.0 - resetP)

        let walkPhase = (t / 0.68) * .pi * 2.0
        let stepSway = CGFloat(sin(walkPhase)) * CGFloat(walkEnv)
        let struggle = CGFloat(sin((t / 0.44) * .pi * 2.0)) * CGFloat(tiedEnv)
        let startle = CGFloat((c > 0.13 && c < 0.18) ? sin(((c - 0.13) / 0.05) * .pi) * 3.8 : 0.0)
        let bodySway = stepSway * 0.95 + struggle * 0.45
        let bodyBob = -abs(stepSway) * 1.0 - startle - abs(struggle) * 0.35
        let bodyDeg = Double(stepSway) * 1.2 + Double(struggle) * 3.1

        return ZStack {
            streetDressYankCues(c: c)

            ZStack {
                streetDressBodySilhouette(t: t, walkPhase: walkPhase, walkEnv: walkEnv, midArmEnv: midArmEnv, tiedEnv: tiedEnv)
                streetDressFourStageLayers(s1Op: s1Op, s2Op: s2Op, s3Op: s3Op, tiedEnv: tiedEnv, knotEnv: knotEnv, struggle: struggle, t: t)
            }
            .offset(x: bodySway, y: bodyBob)
            .rotationEffect(.degrees(bodyDeg), anchor: UnitPoint(x: 0.5, y: 152.0 / 164.0))

            streetDressPrankHands(c: c)
        }
    }

    private func streetDressYankCues(c: Double) -> some View {
        let yankOp = smooth01(0.12, 0.14, c) * (1.0 - smooth01(0.19, 0.24, c))
        let yankY = CGFloat(16.0 - smooth01(0.12, 0.24, c) * 52.0)
        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 31, y: 94)); p.addLine(to: CGPoint(x: 31, y: 60))
                p.move(to: CGPoint(x: 27.5, y: 65)); p.addLine(to: CGPoint(x: 31, y: 59)); p.addLine(to: CGPoint(x: 34.5, y: 65))
                p.move(to: CGPoint(x: 89, y: 94)); p.addLine(to: CGPoint(x: 89, y: 60))
                p.move(to: CGPoint(x: 85.5, y: 65)); p.addLine(to: CGPoint(x: 89, y: 59)); p.addLine(to: CGPoint(x: 92.5, y: 65))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 36, y: 86)); p.addLine(to: CGPoint(x: 36, y: 66))
                p.move(to: CGPoint(x: 84, y: 86)); p.addLine(to: CGPoint(x: 84, y: 66))
            }
            .stroke(Color.white.opacity(0.72), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
        }
        .offset(y: yankY)
        .opacity(yankOp)
    }

    private func streetDressBodySilhouette(t: Double, walkPhase: Double, walkEnv: Double, midArmEnv: Double, tiedEnv: Double) -> some View {
        let leftStep = max(0, CGFloat(sin(walkPhase))) * CGFloat(walkEnv)
        let rightStep = max(0, CGFloat(-sin(walkPhase))) * CGFloat(walkEnv)
        let kneeQuiver = CGFloat(sin((t / 0.44) * .pi * 2.0)) * 0.35 * CGFloat(tiedEnv)
        let bustBounce = CGFloat(-abs(sin((t / 0.92) * .pi * 2.0))) * 0.65
        let hairSway = sin((t / 0.72) * .pi * 2.0) * 1.5
        let normalOp = max(0.0, 1.0 - midArmEnv - tiedEnv)
        let headVisibleOp = 1.0 - tiedEnv

        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 60, y: 15.0))
                p.addCurve(to: CGPoint(x: 49.6, y: 27.6), control1: CGPoint(x: 51.8, y: 15.0), control2: CGPoint(x: 49.4, y: 20.4))
                p.addCurve(to: CGPoint(x: 43.4, y: 49.8), control1: CGPoint(x: 48.4, y: 35.4), control2: CGPoint(x: 45.6, y: 42.6))
                p.move(to: CGPoint(x: 60, y: 15.0))
                p.addCurve(to: CGPoint(x: 70.4, y: 27.6), control1: CGPoint(x: 68.2, y: 15.0), control2: CGPoint(x: 70.6, y: 20.4))
                p.addCurve(to: CGPoint(x: 76.6, y: 49.8), control1: CGPoint(x: 71.6, y: 35.4), control2: CGPoint(x: 74.4, y: 42.6))
                p.move(to: CGPoint(x: 53.4, y: 18.6)); p.addCurve(to: CGPoint(x: 49.0, y: 40.5), control1: CGPoint(x: 51.6, y: 24.2), control2: CGPoint(x: 50.8, y: 32.0))
                p.move(to: CGPoint(x: 66.6, y: 18.6)); p.addCurve(to: CGPoint(x: 71.0, y: 40.5), control1: CGPoint(x: 68.4, y: 24.2), control2: CGPoint(x: 69.2, y: 32.0))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
            .rotationEffect(.degrees(hairSway), anchor: UnitPoint(x: 0.5, y: 24.0 / 164.0))

            ZStack {
                Ellipse().fill(darkFill.opacity(0.84)).overlay(Ellipse().stroke(Color.white, lineWidth: 1.85))
                    .frame(width: 10.8, height: 13.8).position(x: 60, y: 24.2)
                Path { p in
                    p.move(to: CGPoint(x: 55.0, y: 21.8))
                    p.addQuadCurve(to: CGPoint(x: 60.5, y: 20.4), control: CGPoint(x: 58.5, y: 23.8))
                    p.addQuadCurve(to: CGPoint(x: 65.0, y: 21.8), control: CGPoint(x: 62.8, y: 23.4))
                }
                .stroke(Color(white: 0.90), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                Ellipse().fill(pink).frame(width: 3.2, height: 4.0).position(x: 60, y: 27.8)
                    .opacity(midArmEnv)
            }
            .opacity(headVisibleOp)

            Path { p in
                p.move(to: CGPoint(x: 57.2, y: 31.0))
                p.addCurve(to: CGPoint(x: 46.6, y: 35.8), control1: CGPoint(x: 55.0, y: 33.8), control2: CGPoint(x: 51.4, y: 35.0))
                p.addCurve(to: CGPoint(x: 39.2, y: 68.5), control1: CGPoint(x: 42.8, y: 42.6), control2: CGPoint(x: 40.4, y: 54.0))
                p.addCurve(to: CGPoint(x: 43.2, y: 69.0), control1: CGPoint(x: 39.0, y: 72.0), control2: CGPoint(x: 42.4, y: 72.5))
                p.addCurve(to: CGPoint(x: 46.8, y: 42.2), control1: CGPoint(x: 44.6, y: 58.0), control2: CGPoint(x: 46.2, y: 49.0))
                p.move(to: CGPoint(x: 62.8, y: 31.0))
                p.addCurve(to: CGPoint(x: 73.4, y: 35.8), control1: CGPoint(x: 65.0, y: 33.8), control2: CGPoint(x: 68.6, y: 35.0))
                p.addCurve(to: CGPoint(x: 80.8, y: 68.5), control1: CGPoint(x: 77.2, y: 42.6), control2: CGPoint(x: 79.6, y: 54.0))
                p.addCurve(to: CGPoint(x: 76.8, y: 69.0), control1: CGPoint(x: 81.0, y: 72.0), control2: CGPoint(x: 77.6, y: 72.5))
                p.addCurve(to: CGPoint(x: 73.2, y: 42.2), control1: CGPoint(x: 75.4, y: 58.0), control2: CGPoint(x: 73.8, y: 49.0))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
            .opacity(normalOp)

            Path { p in
                p.move(to: CGPoint(x: 57.2, y: 31.0))
                p.addCurve(to: CGPoint(x: 45.8, y: 36.8), control1: CGPoint(x: 54.8, y: 34.0), control2: CGPoint(x: 51.0, y: 35.8))
                p.addCurve(to: CGPoint(x: 36.2, y: 56.0), control1: CGPoint(x: 39.6, y: 41.2), control2: CGPoint(x: 35.4, y: 48.2))
                p.addCurve(to: CGPoint(x: 40.8, y: 55.6), control1: CGPoint(x: 36.8, y: 58.8), control2: CGPoint(x: 40.2, y: 58.6))
                p.addCurve(to: CGPoint(x: 46.6, y: 42.2), control1: CGPoint(x: 41.4, y: 50.0), control2: CGPoint(x: 43.8, y: 45.0))
                p.move(to: CGPoint(x: 62.8, y: 31.0))
                p.addCurve(to: CGPoint(x: 74.2, y: 36.8), control1: CGPoint(x: 65.2, y: 34.0), control2: CGPoint(x: 69.0, y: 35.8))
                p.addCurve(to: CGPoint(x: 83.8, y: 56.0), control1: CGPoint(x: 80.4, y: 41.2), control2: CGPoint(x: 84.6, y: 48.2))
                p.addCurve(to: CGPoint(x: 79.2, y: 55.6), control1: CGPoint(x: 83.2, y: 58.8), control2: CGPoint(x: 79.8, y: 58.6))
                p.addCurve(to: CGPoint(x: 73.4, y: 42.2), control1: CGPoint(x: 78.6, y: 50.0), control2: CGPoint(x: 76.2, y: 45.0))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.95, lineCap: .round, lineJoin: .round))
            .opacity(midArmEnv)

            Path { p in
                p.move(to: CGPoint(x: 57.2, y: 31.2))
                p.addCurve(to: CGPoint(x: 45.6, y: 38.4), control1: CGPoint(x: 54.8, y: 34.4), control2: CGPoint(x: 50.8, y: 36.2))
                p.addCurve(to: CGPoint(x: 41.2, y: 26.2), control1: CGPoint(x: 41.6, y: 36.2), control2: CGPoint(x: 39.6, y: 31.4))
                p.move(to: CGPoint(x: 62.8, y: 31.2))
                p.addCurve(to: CGPoint(x: 74.4, y: 38.4), control1: CGPoint(x: 65.2, y: 34.4), control2: CGPoint(x: 69.2, y: 36.2))
                p.addCurve(to: CGPoint(x: 78.8, y: 26.2), control1: CGPoint(x: 78.4, y: 36.2), control2: CGPoint(x: 80.4, y: 31.4))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.95, lineCap: .round, lineJoin: .round))
            .opacity(tiedEnv)

            Path { p in
                p.move(to: CGPoint(x: 48.2, y: 57.8))
                p.addCurve(to: CGPoint(x: 50.2, y: 68.2), control1: CGPoint(x: 49.4, y: 61.5), control2: CGPoint(x: 50.4, y: 65.2))
                p.addCurve(to: CGPoint(x: 37.8, y: 87.2), control1: CGPoint(x: 45.0, y: 74.0), control2: CGPoint(x: 37.8, y: 79.6))
                p.addCurve(to: CGPoint(x: 45.4, y: 116.5), control1: CGPoint(x: 37.8, y: 97.4), control2: CGPoint(x: 41.4, y: 107.6))
                p.move(to: CGPoint(x: 71.8, y: 57.8))
                p.addCurve(to: CGPoint(x: 69.8, y: 68.2), control1: CGPoint(x: 70.6, y: 61.5), control2: CGPoint(x: 69.6, y: 65.2))
                p.addCurve(to: CGPoint(x: 82.2, y: 87.2), control1: CGPoint(x: 75.0, y: 74.0), control2: CGPoint(x: 82.2, y: 79.6))
                p.addCurve(to: CGPoint(x: 74.6, y: 116.5), control1: CGPoint(x: 82.2, y: 97.4), control2: CGPoint(x: 78.6, y: 107.6))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round, lineJoin: .round))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 45.8, y: 42.2))
                    p.addCurve(to: CGPoint(x: 59.0, y: 52.6), control1: CGPoint(x: 38.2, y: 54.8), control2: CGPoint(x: 50.6, y: 63.8))
                    p.move(to: CGPoint(x: 74.2, y: 42.2))
                    p.addCurve(to: CGPoint(x: 61.0, y: 52.6), control1: CGPoint(x: 81.8, y: 54.8), control2: CGPoint(x: 69.4, y: 63.8))
                }
                .fill(darkFill.opacity(0.88))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 45.8, y: 42.2))
                        p.addCurve(to: CGPoint(x: 59.0, y: 52.6), control1: CGPoint(x: 38.2, y: 54.8), control2: CGPoint(x: 50.6, y: 63.8))
                        p.move(to: CGPoint(x: 74.2, y: 42.2))
                        p.addCurve(to: CGPoint(x: 61.0, y: 52.6), control1: CGPoint(x: 81.8, y: 54.8), control2: CGPoint(x: 69.4, y: 63.8))
                    }.stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))
                )
                Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 48.8, y: 54.0)
                Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 71.2, y: 54.0)
            }
            .offset(y: bustBounce)

            Circle().fill(Color.white).frame(width: 2.3, height: 2.3).position(x: 60, y: 70.8)
            Path { p in
                p.move(to: CGPoint(x: 50.4, y: 78.8)); p.addCurve(to: CGPoint(x: 58.2, y: 91.0), control1: CGPoint(x: 53.2, y: 83.0), control2: CGPoint(x: 55.6, y: 87.0))
                p.move(to: CGPoint(x: 69.6, y: 78.8)); p.addCurve(to: CGPoint(x: 61.8, y: 91.0), control1: CGPoint(x: 66.8, y: 83.0), control2: CGPoint(x: 64.4, y: 87.0))
                p.move(to: CGPoint(x: 60.0, y: 86.8)); p.addLine(to: CGPoint(x: 60.0, y: 91.0))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 58.2, y: 91.0)); p.addQuadCurve(to: CGPoint(x: 61.8, y: 91.0), control: CGPoint(x: 60.0, y: 92.8))
                p.move(to: CGPoint(x: 58.2, y: 91.0)); p.addCurve(to: CGPoint(x: 55.2, y: 116.5), control1: CGPoint(x: 56.2, y: 100.8), control2: CGPoint(x: 55.4, y: 109.2))
                p.move(to: CGPoint(x: 61.8, y: 91.0)); p.addCurve(to: CGPoint(x: 64.8, y: 116.5), control1: CGPoint(x: 63.8, y: 100.8), control2: CGPoint(x: 64.6, y: 109.2))
            }
            .stroke(Color(white: 0.80), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 44.6, y: 111.5)); p.addCurve(to: CGPoint(x: 48.2, y: 152.2), control1: CGPoint(x: 44.6, y: 125.0), control2: CGPoint(x: 46.2, y: 139.0))
                    p.move(to: CGPoint(x: 55.4, y: 111.5)); p.addCurve(to: CGPoint(x: 53.6, y: 152.2), control1: CGPoint(x: 56.0, y: 125.0), control2: CGPoint(x: 55.0, y: 139.0))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(Color.white, lineWidth: 1.45))
                    .overlay(Rectangle().fill(pink).frame(height: 1.2).padding(.horizontal, 1.2), alignment: .bottom)
                    .frame(width: 6.8, height: 5.6).position(x: 50.8, y: 155.0)
            }
            .offset(x: kneeQuiver, y: -leftStep * 2.2)
            .rotationEffect(.degrees(Double(leftStep) * 1.2), anchor: UnitPoint(x: 50.0 / 120.0, y: 116.0 / 164.0))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 75.4, y: 111.5)); p.addCurve(to: CGPoint(x: 71.8, y: 152.2), control1: CGPoint(x: 75.4, y: 125.0), control2: CGPoint(x: 73.8, y: 139.0))
                    p.move(to: CGPoint(x: 64.6, y: 111.5)); p.addCurve(to: CGPoint(x: 66.4, y: 152.2), control1: CGPoint(x: 64.0, y: 125.0), control2: CGPoint(x: 65.0, y: 139.0))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(Color.white, lineWidth: 1.45))
                    .overlay(Rectangle().fill(pink).frame(height: 1.2).padding(.horizontal, 1.2), alignment: .bottom)
                    .frame(width: 6.8, height: 5.6).position(x: 69.2, y: 155.0)
            }
            .offset(x: -kneeQuiver, y: -rightStep * 2.2)
            .rotationEffect(.degrees(Double(-rightStep) * 1.2), anchor: UnitPoint(x: 70.0 / 120.0, y: 116.0 / 164.0))
        }
        .compositingGroup().opacity(0.60)
    }
    private func streetDressFourStageLayers(s1Op: Double, s2Op: Double, s3Op: Double, tiedEnv: Double, knotEnv: Double, struggle: CGFloat, t: Double) -> some View {
        let s1Path = Path { p in
            p.move(to: CGPoint(x: 46.6, y: 42.6)); p.addQuadCurve(to: CGPoint(x: 73.4, y: 42.6), control: CGPoint(x: 60.0, y: 47.2))
            p.addCurve(to: CGPoint(x: 70.6, y: 60.2), control1: CGPoint(x: 78.2, y: 50.4), control2: CGPoint(x: 74.6, y: 56.8))
            p.addCurve(to: CGPoint(x: 70.0, y: 69.4), control1: CGPoint(x: 69.4, y: 63.6), control2: CGPoint(x: 69.2, y: 66.6))
            p.addCurve(to: CGPoint(x: 83.2, y: 87.6), control1: CGPoint(x: 76.0, y: 74.8), control2: CGPoint(x: 83.0, y: 80.2))
            p.addCurve(to: CGPoint(x: 78.0, y: 110.2), control1: CGPoint(x: 83.4, y: 95.8), control2: CGPoint(x: 80.6, y: 103.6))
            p.addQuadCurve(to: CGPoint(x: 42.0, y: 110.2), control: CGPoint(x: 60.0, y: 115.6))
            p.addCurve(to: CGPoint(x: 36.8, y: 87.6), control1: CGPoint(x: 39.4, y: 103.6), control2: CGPoint(x: 36.6, y: 95.8))
            p.addCurve(to: CGPoint(x: 50.0, y: 69.4), control1: CGPoint(x: 37.0, y: 80.2), control2: CGPoint(x: 44.0, y: 74.8))
            p.addCurve(to: CGPoint(x: 49.4, y: 60.2), control1: CGPoint(x: 50.8, y: 66.6), control2: CGPoint(x: 50.6, y: 63.6))
            p.addCurve(to: CGPoint(x: 46.6, y: 42.6), control1: CGPoint(x: 45.4, y: 56.8), control2: CGPoint(x: 41.8, y: 50.4))
            p.closeSubpath()
        }
        let s2Path = Path { p in
            p.move(to: CGPoint(x: 46.6, y: 42.6)); p.addQuadCurve(to: CGPoint(x: 73.4, y: 42.6), control: CGPoint(x: 60.0, y: 47.2))
            p.addCurve(to: CGPoint(x: 73.8, y: 61.6), control1: CGPoint(x: 78.0, y: 50.2), control2: CGPoint(x: 75.4, y: 56.4))
            p.addCurve(to: CGPoint(x: 77.0, y: 76.2), control1: CGPoint(x: 78.6, y: 65.4), control2: CGPoint(x: 80.4, y: 71.2))
            p.addQuadCurve(to: CGPoint(x: 60.0, y: 77.6), control: CGPoint(x: 68.5, y: 79.8))
            p.addQuadCurve(to: CGPoint(x: 43.0, y: 76.2), control: CGPoint(x: 51.5, y: 79.8))
            p.addCurve(to: CGPoint(x: 46.2, y: 61.6), control1: CGPoint(x: 39.6, y: 71.2), control2: CGPoint(x: 41.4, y: 65.4))
            p.addCurve(to: CGPoint(x: 46.6, y: 42.6), control1: CGPoint(x: 44.6, y: 56.4), control2: CGPoint(x: 42.0, y: 50.2))
            p.closeSubpath()
        }
        let s3Path = Path { p in
            p.move(to: CGPoint(x: 44.5, y: 29.0)); p.addQuadCurve(to: CGPoint(x: 75.5, y: 29.0), control: CGPoint(x: 60.0, y: 25.0))
            p.addCurve(to: CGPoint(x: 79.6, y: 46.8), control1: CGPoint(x: 81.5, y: 33.8), control2: CGPoint(x: 83.2, y: 41.0))
            p.addQuadCurve(to: CGPoint(x: 60.0, y: 47.4), control: CGPoint(x: 70.0, y: 49.8))
            p.addQuadCurve(to: CGPoint(x: 40.4, y: 46.8), control: CGPoint(x: 50.0, y: 49.8))
            p.addCurve(to: CGPoint(x: 44.5, y: 29.0), control1: CGPoint(x: 36.8, y: 41.0), control2: CGPoint(x: 38.5, y: 33.8))
            p.closeSubpath()
        }
        let sw1 = (t.truncatingRemainder(dividingBy: 0.68)) / 0.68
        let sw2 = ((t + 0.34).truncatingRemainder(dividingBy: 0.68)) / 0.68
        let pokeL = CGFloat(max(0.0, sin((t / 0.34) * .pi * 2.0)))
        let pokeR = CGFloat(max(0.0, -sin((t / 0.34) * .pi * 2.0)))
        let bulgeL = pokeL * -6.2
        let bulgeR = pokeR * 6.2
        let bulgeTopY = CGFloat(max(0.0, sin((t / 0.42) * .pi * 2.0))) * -3.6
        let ruf1 = CGFloat(sin((t / 0.28) * .pi * 2.0) * 1.9)
        let ruf2 = CGFloat(sin((t / 0.34) * .pi * 2.0 + 1.8) * 2.1)
        let ruf3 = CGFloat(sin((t / 0.28) * .pi * 2.0 + 3.4) * 1.9)
        let foldShift = CGFloat(sin((t / 0.32) * .pi * 2.0) * 1.6)
        let hoodSX = CGFloat(1.0 + sin((t / 0.36) * .pi * 2.0) * 0.10)
        let hoodSY = CGFloat(1.0 - sin((t / 0.36) * .pi * 2.0) * 0.07)
        let hoodPath = Path { p in
            p.move(to: CGPoint(x: 55.5, y: 11.2))
            p.addCurve(
                to: CGPoint(x: 36.8 - pokeL * 6.2, y: 31.6 - pokeL * 1.4),
                control1: CGPoint(x: 43.5 - pokeL * 2.8, y: 15.5),
                control2: CGPoint(x: 33.4 - pokeL * 7.5, y: 23.0 - pokeL * 1.8)
            )
            p.addCurve(
                to: CGPoint(x: 47.6, y: 41.4 + ruf1 * 0.5),
                control1: CGPoint(x: 38.0 - pokeL * 3.2, y: 38.2),
                control2: CGPoint(x: 43.0, y: 41.2 + ruf1)
            )
            p.addQuadCurve(to: CGPoint(x: 55.6, y: 41.2 - ruf1 * 0.6), control: CGPoint(x: 51.6, y: 38.6 + ruf1))
            p.addQuadCurve(to: CGPoint(x: 64.4, y: 41.2 + ruf2 * 0.6), control: CGPoint(x: 60.0, y: 37.8 + ruf2))
            p.addQuadCurve(to: CGPoint(x: 72.4, y: 41.4 + ruf3 * 0.5), control: CGPoint(x: 68.4, y: 38.6 + ruf3))
            p.addCurve(
                to: CGPoint(x: 83.2 + pokeR * 6.2, y: 31.6 - pokeR * 1.4),
                control1: CGPoint(x: 77.0, y: 41.2 + ruf3),
                control2: CGPoint(x: 82.0 + pokeR * 3.2, y: 38.2)
            )
            p.addCurve(
                to: CGPoint(x: 64.5, y: 11.2),
                control1: CGPoint(x: 86.6 + pokeR * 7.5, y: 23.0 - pokeR * 1.8),
                control2: CGPoint(x: 76.5 + pokeR * 2.8, y: 15.5)
            )
            p.closeSubpath()
        }

        return ZStack {
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 50.0, y: 34.6)); p.addLine(to: CGPoint(x: 48.4, y: 42.6))
                    p.move(to: CGPoint(x: 70.0, y: 34.6)); p.addLine(to: CGPoint(x: 71.6, y: 42.6))
                }.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                s1Path.fill(darkFill.opacity(0.95))
                s1Path.fill(pink.opacity(0.34))
                s1Path.stroke(pink, style: StrokeStyle(lineWidth: 2.05, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 46.2, y: 56.8)); p.addQuadCurve(to: CGPoint(x: 59.2, y: 56.6), control: CGPoint(x: 53.5, y: 60.4))
                    p.move(to: CGPoint(x: 73.8, y: 56.8)); p.addQuadCurve(to: CGPoint(x: 60.8, y: 56.6), control: CGPoint(x: 66.5, y: 60.4))
                    p.move(to: CGPoint(x: 50.2, y: 69.4)); p.addQuadCurve(to: CGPoint(x: 69.8, y: 69.4), control: CGPoint(x: 60.0, y: 72.2))
                    p.move(to: CGPoint(x: 41.0, y: 88.2)); p.addQuadCurve(to: CGPoint(x: 79.0, y: 88.2), control: CGPoint(x: 60.0, y: 92.6))
                    p.move(to: CGPoint(x: 43.4, y: 107.2)); p.addQuadCurve(to: CGPoint(x: 76.6, y: 107.2), control: CGPoint(x: 60.0, y: 112.2))
                }.stroke(Color.white.opacity(0.52), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
            }
            .offset(y: CGFloat(-(1.0 - s1Op) * 8.0))
            .opacity(s1Op)

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 50.0, y: 34.6)); p.addLine(to: CGPoint(x: 48.4, y: 42.6))
                    p.move(to: CGPoint(x: 70.0, y: 34.6)); p.addLine(to: CGPoint(x: 71.6, y: 42.6))
                }.stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                s2Path.fill(darkFill.opacity(0.96))
                s2Path.fill(pink.opacity(0.38))
                s2Path.stroke(pink, style: StrokeStyle(lineWidth: 2.05, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 44.0, y: 66.2)); p.addQuadCurve(to: CGPoint(x: 60.0, y: 67.2), control: CGPoint(x: 52.0, y: 69.8))
                    p.addQuadCurve(to: CGPoint(x: 76.0, y: 66.2), control: CGPoint(x: 68.0, y: 69.8))
                    p.move(to: CGPoint(x: 43.4, y: 72.0)); p.addQuadCurve(to: CGPoint(x: 60.0, y: 73.0), control: CGPoint(x: 52.0, y: 75.4))
                    p.addQuadCurve(to: CGPoint(x: 76.6, y: 72.0), control: CGPoint(x: 68.0, y: 75.4))
                }.stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            }
            .offset(y: CGFloat((1.0 - s2Op) * 6.0))
            .opacity(s2Op)

            ZStack {
                s3Path.fill(darkFill.opacity(0.96))
                s3Path.fill(pink.opacity(0.40))
                s3Path.stroke(pink, style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 41.6, y: 37.2)); p.addQuadCurve(to: CGPoint(x: 60.0, y: 38.2), control: CGPoint(x: 51.0, y: 40.8))
                    p.addQuadCurve(to: CGPoint(x: 78.4, y: 37.2), control: CGPoint(x: 69.0, y: 40.8))
                    p.move(to: CGPoint(x: 41.2, y: 43.0)); p.addQuadCurve(to: CGPoint(x: 60.0, y: 43.8), control: CGPoint(x: 51.0, y: 46.2))
                    p.addQuadCurve(to: CGPoint(x: 78.8, y: 43.0), control: CGPoint(x: 69.0, y: 46.2))
                }.stroke(Color.white.opacity(0.78), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
            }
            .offset(y: CGFloat((1.0 - s3Op) * 6.0))
            .opacity(s3Op)

            ZStack {
                hoodPath.fill(darkFill.opacity(0.96))
                hoodPath.fill(pink.opacity(0.38))
                hoodPath.stroke(pink, style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))

                Path { p in
                    p.move(to: CGPoint(x: 46.5, y: 23.2))
                    p.addCurve(to: CGPoint(x: 45.4, y: 36.2), control1: CGPoint(x: 38.8, y: 26.6), control2: CGPoint(x: 38.0, y: 32.8))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                .offset(x: bulgeL, y: bulgeL * 0.42)

                Path { p in
                    p.move(to: CGPoint(x: 73.5, y: 23.2))
                    p.addCurve(to: CGPoint(x: 74.6, y: 36.2), control1: CGPoint(x: 81.2, y: 26.6), control2: CGPoint(x: 82.0, y: 32.8))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                .offset(x: bulgeR, y: -bulgeR * 0.42)

                Path { p in
                    p.move(to: CGPoint(x: 51.5, y: 20.6)); p.addQuadCurve(to: CGPoint(x: 68.5, y: 20.6), control: CGPoint(x: 60.0, y: 15.2))
                }
                .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
                .offset(y: bulgeTopY)

                Path { p in
                    p.move(to: CGPoint(x: 46.4, y: 39.2 + ruf1 * 0.5))
                    p.addQuadCurve(to: CGPoint(x: 56.2, y: 39.0 - ruf1 * 0.4), control: CGPoint(x: 51.4, y: 42.4 + ruf1))
                    p.addQuadCurve(to: CGPoint(x: 65.2, y: 39.0 + ruf2 * 0.4), control: CGPoint(x: 60.4, y: 42.6 + ruf2))
                    p.addQuadCurve(to: CGPoint(x: 74.6, y: 39.2 + ruf3 * 0.5), control: CGPoint(x: 70.0, y: 42.4 + ruf3))
                }.stroke(Color.white.opacity(0.62), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))

                Path { p in
                    p.move(to: CGPoint(x: 57.0, y: 13.0)); p.addQuadCurve(to: CGPoint(x: 47.8 + foldShift, y: 38.0), control: CGPoint(x: 51.2 - pokeL * 3.0, y: 24.5))
                    p.move(to: CGPoint(x: 63.0, y: 13.0)); p.addQuadCurve(to: CGPoint(x: 72.2 - foldShift, y: 38.0), control: CGPoint(x: 68.8 + pokeR * 3.0, y: 24.5))
                    p.move(to: CGPoint(x: 59.2, y: 13.2)); p.addQuadCurve(to: CGPoint(x: 54.4 - foldShift * 0.6, y: 38.4), control: CGPoint(x: 55.6 + foldShift, y: 25.0))
                    p.move(to: CGPoint(x: 60.8, y: 13.2)); p.addQuadCurve(to: CGPoint(x: 65.6 + foldShift * 0.6, y: 38.4), control: CGPoint(x: 64.4 - foldShift, y: 25.0))
                }.stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))

                ZStack {
                    Path { p in
                        p.move(to: CGPoint(x: 57.4, y: 10.6))
                        p.addCurve(to: CGPoint(x: 55.6, y: 2.8), control1: CGPoint(x: 51.0, y: 6.2), control2: CGPoint(x: 49.0, y: 1.4))
                        p.addCurve(to: CGPoint(x: 60.0, y: 9.6), control1: CGPoint(x: 58.0, y: 3.4), control2: CGPoint(x: 59.2, y: 6.8))
                        p.addCurve(to: CGPoint(x: 64.4, y: 2.8), control1: CGPoint(x: 60.8, y: 6.8), control2: CGPoint(x: 62.0, y: 3.4))
                        p.addCurve(to: CGPoint(x: 62.6, y: 10.6), control1: CGPoint(x: 71.0, y: 1.4), control2: CGPoint(x: 69.0, y: 6.2))
                        p.closeSubpath()
                    }
                    .fill(pink.opacity(0.48))
                    .overlay(
                        Path { p in
                            p.move(to: CGPoint(x: 57.4, y: 10.6))
                            p.addCurve(to: CGPoint(x: 55.6, y: 2.8), control1: CGPoint(x: 51.0, y: 6.2), control2: CGPoint(x: 49.0, y: 1.4))
                            p.addCurve(to: CGPoint(x: 60.0, y: 9.6), control1: CGPoint(x: 58.0, y: 3.4), control2: CGPoint(x: 59.2, y: 6.8))
                            p.addCurve(to: CGPoint(x: 64.4, y: 2.8), control1: CGPoint(x: 60.8, y: 6.8), control2: CGPoint(x: 62.0, y: 3.4))
                            p.addCurve(to: CGPoint(x: 62.6, y: 10.6), control1: CGPoint(x: 71.0, y: 1.4), control2: CGPoint(x: 69.0, y: 6.2))
                            p.move(to: CGPoint(x: 56.2, y: 11.0)); p.addQuadCurve(to: CGPoint(x: 47.2, y: 17.0), control: CGPoint(x: 50.2, y: 13.2))
                            p.move(to: CGPoint(x: 63.8, y: 11.0)); p.addQuadCurve(to: CGPoint(x: 72.8, y: 17.0), control: CGPoint(x: 69.8, y: 13.2))
                        }.stroke(pink, style: StrokeStyle(lineWidth: 1.55, lineCap: .round, lineJoin: .round))
                    )
                    Circle().fill(darkFill).overlay(Circle().stroke(Color.white, lineWidth: 1.25))
                        .frame(width: 4.4, height: 4.4).position(x: 60, y: 10.8)
                }
                .scaleEffect(CGFloat(0.4 + 0.6 * knotEnv), anchor: UnitPoint(x: 0.5, y: 10.8 / 164.0))
                .opacity(knotEnv)

                Path { p in
                    p.move(to: CGPoint(x: 33.0, y: 21.0)); p.addQuadCurve(to: CGPoint(x: 33.0, y: 36.0), control: CGPoint(x: 28.2, y: 28.5))
                    p.move(to: CGPoint(x: 29.4, y: 23.4)); p.addQuadCurve(to: CGPoint(x: 29.4, y: 33.6), control: CGPoint(x: 26.0, y: 28.5))
                    p.move(to: CGPoint(x: 87.0, y: 21.0)); p.addQuadCurve(to: CGPoint(x: 87.0, y: 36.0), control: CGPoint(x: 91.8, y: 28.5))
                    p.move(to: CGPoint(x: 90.6, y: 23.4)); p.addQuadCurve(to: CGPoint(x: 90.6, y: 33.6), control: CGPoint(x: 94.0, y: 28.5))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                .opacity(0.32 + 0.68 * Double(abs(struggle)))

                Text("!?").font(.system(size: 7.4, weight: .black, design: .rounded)).foregroundStyle(pink)
                    .position(x: 76, y: 8.5).opacity(knotEnv)

                Circle().fill(pink).frame(width: 2.6, height: 3.4)
                    .position(x: 35.0 - CGFloat(sw1 * 10.0), y: 24.0 + CGFloat(sw1 * 11.0)).opacity(sin(sw1 * .pi))
                Circle().fill(pink).frame(width: 2.6, height: 3.4)
                    .position(x: 85.0 + CGFloat(sw2 * 10.0), y: 24.0 + CGFloat(sw2 * 11.0)).opacity(sin(sw2 * .pi))
            }
            .scaleEffect(x: hoodSX, y: hoodSY, anchor: UnitPoint(x: 0.5, y: 28.0 / 164.0))
            .rotationEffect(.degrees(Double(struggle) * 5.0), anchor: UnitPoint(x: 0.5, y: 28.0 / 164.0))
            .opacity(tiedEnv)
        }
    }

    private func streetDressPrankHands(c: Double) -> some View {
        let hIn = smooth01(0.09, 0.12, c)
        let hOut = 1.0 - smooth01(0.25, 0.30, c)
        let hOp = hIn * hOut
        let liftP = smooth01(0.12, 0.18, c)
        let tieP = smooth01(0.18, 0.22, c)
        let pullAway = smooth01(0.25, 0.30, c)
        let hx = CGFloat((1.0 - hIn) * -18.0 + liftP * 4.0 + tieP * 9.0 - pullAway * 22.0)
        let hy = CGFloat(-liftP * 66.0 - tieP * 24.0)

        return ZStack {
            RoundedRectangle(cornerRadius: 2.6).fill(darkFill)
                .overlay(RoundedRectangle(cornerRadius: 2.6).stroke(Color.white, lineWidth: 1.55))
                .frame(width: 9.8, height: 7.4).position(x: 36.5, y: 100.0)
                .offset(x: hx, y: hy)
            RoundedRectangle(cornerRadius: 2.6).fill(darkFill)
                .overlay(RoundedRectangle(cornerRadius: 2.6).stroke(Color.white, lineWidth: 1.55))
                .frame(width: 9.8, height: 7.4).position(x: 83.5, y: 100.0)
                .offset(x: -hx, y: hy)
        }
        .opacity(hOp)
    }



    private func blindfoldWaddleScene(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 4.8)) / 4.8
        let waddlePhase = (t / 0.60) * .pi * 2.0
        let swayBase = CGFloat(sin(waddlePhase))
        let stumbleEnv = (c > 0.44 && c < 0.59) ? sin(((c - 0.44) / 0.15) * .pi) : 0.0
        let bodyX = swayBase * CGFloat(2.9 + 1.3 * stumbleEnv)
        let bodyY = -abs(swayBase) * 1.6 + CGFloat(stumbleEnv * 2.4)
        let bodyDeg = Double(swayBase) * (4.4 + 2.4 * stumbleEnv)

        return ZStack {
            bwBodyAndArms(t: t, waddlePhase: waddlePhase, stumbleEnv: stumbleEnv)
            bwLockedShiestyHead(t: t, stumbleEnv: stumbleEnv)
            bwAnklePantsAndLace(waddlePhase: waddlePhase)
        }
        .offset(x: bodyX, y: bodyY)
        .rotationEffect(.degrees(bodyDeg), anchor: UnitPoint(x: 0.5, y: 146.0 / 164.0))
    }

    private func bwBodyAndArms(t: Double, waddlePhase: Double, stumbleEnv: Double) -> some View {
        let leftStep = max(0, CGFloat(sin(waddlePhase)))
        let rightStep = max(0, CGFloat(-sin(waddlePhase)))
        let bustBounce = CGFloat(-abs(sin((t / 0.48) * .pi * 2.0))) * 2.2
        let armPhase = (t / 1.20) * .pi * 2.0
        let armSweep = cos(armPhase)
        let armDeg = -armSweep * 8.5
        let feelLOp = 0.22 + 0.70 * (0.5 + 0.5 * armSweep)
        let feelROp = 0.22 + 0.70 * (0.5 - 0.5 * armSweep)

        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 56.4, y: 35.6)); p.addQuadCurve(to: CGPoint(x: 47.4, y: 37.4), control: CGPoint(x: 51.6, y: 37.2))
                p.move(to: CGPoint(x: 63.6, y: 35.6)); p.addQuadCurve(to: CGPoint(x: 72.6, y: 37.4), control: CGPoint(x: 68.4, y: 37.2))
            }
            .stroke(Color(white: 0.80), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 48.2, y: 57.8))
                p.addCurve(to: CGPoint(x: 50.2, y: 68.2), control1: CGPoint(x: 49.4, y: 61.5), control2: CGPoint(x: 50.4, y: 65.2))
                p.addCurve(to: CGPoint(x: 37.8, y: 87.2), control1: CGPoint(x: 45.0, y: 74.0), control2: CGPoint(x: 37.8, y: 79.6))
                p.addCurve(to: CGPoint(x: 45.6, y: 116.5), control1: CGPoint(x: 37.8, y: 97.4), control2: CGPoint(x: 41.4, y: 107.6))
                p.move(to: CGPoint(x: 71.8, y: 57.8))
                p.addCurve(to: CGPoint(x: 69.8, y: 68.2), control1: CGPoint(x: 70.6, y: 61.5), control2: CGPoint(x: 69.6, y: 65.2))
                p.addCurve(to: CGPoint(x: 82.2, y: 87.2), control1: CGPoint(x: 75.0, y: 74.0), control2: CGPoint(x: 82.2, y: 79.6))
                p.addCurve(to: CGPoint(x: 74.4, y: 116.5), control1: CGPoint(x: 82.2, y: 97.4), control2: CGPoint(x: 78.6, y: 107.6))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round, lineJoin: .round))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 45.8, y: 42.2))
                    p.addCurve(to: CGPoint(x: 59.0, y: 52.6), control1: CGPoint(x: 38.2, y: 54.8), control2: CGPoint(x: 50.6, y: 63.8))
                    p.move(to: CGPoint(x: 74.2, y: 42.2))
                    p.addCurve(to: CGPoint(x: 61.0, y: 52.6), control1: CGPoint(x: 81.8, y: 54.8), control2: CGPoint(x: 69.4, y: 63.8))
                }
                .fill(darkFill.opacity(0.88))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 45.8, y: 42.2))
                        p.addCurve(to: CGPoint(x: 59.0, y: 52.6), control1: CGPoint(x: 38.2, y: 54.8), control2: CGPoint(x: 50.6, y: 63.8))
                        p.move(to: CGPoint(x: 74.2, y: 42.2))
                        p.addCurve(to: CGPoint(x: 61.0, y: 52.6), control1: CGPoint(x: 81.8, y: 54.8), control2: CGPoint(x: 69.4, y: 63.8))
                    }.stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))
                )
                Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 48.8, y: 54.0)
                Circle().fill(pink).frame(width: 4.0, height: 4.0).position(x: 71.2, y: 54.0)
            }
            .offset(y: bustBounce)

            Circle().fill(Color.white).frame(width: 2.3, height: 2.3).position(x: 60, y: 70.8)
            Path { p in
                p.move(to: CGPoint(x: 50.4, y: 78.8)); p.addCurve(to: CGPoint(x: 58.2, y: 91.0), control1: CGPoint(x: 53.2, y: 83.0), control2: CGPoint(x: 55.6, y: 87.0))
                p.move(to: CGPoint(x: 69.6, y: 78.8)); p.addCurve(to: CGPoint(x: 61.8, y: 91.0), control1: CGPoint(x: 66.8, y: 83.0), control2: CGPoint(x: 64.4, y: 87.0))
                p.move(to: CGPoint(x: 60.0, y: 86.8)); p.addLine(to: CGPoint(x: 60.0, y: 91.0))
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 58.2, y: 91.0)); p.addQuadCurve(to: CGPoint(x: 61.8, y: 91.0), control: CGPoint(x: 60.0, y: 92.8))
                p.move(to: CGPoint(x: 58.2, y: 91.0)); p.addCurve(to: CGPoint(x: 55.2, y: 116.5), control1: CGPoint(x: 56.2, y: 100.8), control2: CGPoint(x: 55.4, y: 109.2))
                p.move(to: CGPoint(x: 61.8, y: 91.0)); p.addCurve(to: CGPoint(x: 64.8, y: 116.5), control1: CGPoint(x: 63.8, y: 100.8), control2: CGPoint(x: 64.6, y: 109.2))
            }
            .stroke(Color(white: 0.80), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 47.2, y: 37.0))
                    p.addCurve(to: CGPoint(x: 36.2, y: 47.2), control1: CGPoint(x: 42.4, y: 39.4), control2: CGPoint(x: 39.0, y: 43.2))
                    p.addLine(to: CGPoint(x: 27.4, y: 43.2))
                    p.addCurve(to: CGPoint(x: 26.2, y: 46.4), control1: CGPoint(x: 25.2, y: 42.4), control2: CGPoint(x: 24.0, y: 45.2))
                    p.addLine(to: CGPoint(x: 36.6, y: 50.6))
                    p.addCurve(to: CGPoint(x: 46.2, y: 42.0), control1: CGPoint(x: 40.4, y: 47.8), control2: CGPoint(x: 43.6, y: 44.8))
                }
                .fill(darkFill.opacity(0.78))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 47.2, y: 37.0))
                        p.addCurve(to: CGPoint(x: 36.2, y: 47.2), control1: CGPoint(x: 42.4, y: 39.4), control2: CGPoint(x: 39.0, y: 43.2))
                        p.addLine(to: CGPoint(x: 27.4, y: 43.2))
                        p.addCurve(to: CGPoint(x: 26.2, y: 46.4), control1: CGPoint(x: 25.2, y: 42.4), control2: CGPoint(x: 24.0, y: 45.2))
                        p.addLine(to: CGPoint(x: 36.6, y: 50.6))
                        p.addCurve(to: CGPoint(x: 46.2, y: 42.0), control1: CGPoint(x: 40.4, y: 47.8), control2: CGPoint(x: 43.6, y: 44.8))
                        p.move(to: CGPoint(x: 26.6, y: 43.3)); p.addLine(to: CGPoint(x: 22.2, y: 40.8))
                        p.move(to: CGPoint(x: 25.6, y: 44.8)); p.addLine(to: CGPoint(x: 21.2, y: 44.2))
                        p.move(to: CGPoint(x: 26.2, y: 46.2)); p.addLine(to: CGPoint(x: 22.4, y: 47.6))
                    }.stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                )
                Path { p in
                    p.move(to: CGPoint(x: 19.0, y: 39.6)); p.addQuadCurve(to: CGPoint(x: 19.2, y: 48.8), control: CGPoint(x: 15.6, y: 44.2))
                    p.move(to: CGPoint(x: 16.2, y: 41.6)); p.addQuadCurve(to: CGPoint(x: 16.4, y: 46.8), control: CGPoint(x: 13.8, y: 44.2))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                .opacity(feelLOp)
            }
            .rotationEffect(.degrees(armDeg), anchor: UnitPoint(x: 47.2 / 120.0, y: 39.4 / 164.0))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 72.8, y: 37.0))
                    p.addCurve(to: CGPoint(x: 83.8, y: 47.2), control1: CGPoint(x: 77.6, y: 39.4), control2: CGPoint(x: 81.0, y: 43.2))
                    p.addLine(to: CGPoint(x: 92.6, y: 43.2))
                    p.addCurve(to: CGPoint(x: 93.8, y: 46.4), control1: CGPoint(x: 94.8, y: 42.4), control2: CGPoint(x: 96.0, y: 45.2))
                    p.addLine(to: CGPoint(x: 83.4, y: 50.6))
                    p.addCurve(to: CGPoint(x: 73.8, y: 42.0), control1: CGPoint(x: 79.6, y: 47.8), control2: CGPoint(x: 76.4, y: 44.8))
                }
                .fill(darkFill.opacity(0.78))
                .overlay(
                    Path { p in
                        p.move(to: CGPoint(x: 72.8, y: 37.0))
                        p.addCurve(to: CGPoint(x: 83.8, y: 47.2), control1: CGPoint(x: 77.6, y: 39.4), control2: CGPoint(x: 81.0, y: 43.2))
                        p.addLine(to: CGPoint(x: 92.6, y: 43.2))
                        p.addCurve(to: CGPoint(x: 93.8, y: 46.4), control1: CGPoint(x: 94.8, y: 42.4), control2: CGPoint(x: 96.0, y: 45.2))
                        p.addLine(to: CGPoint(x: 83.4, y: 50.6))
                        p.addCurve(to: CGPoint(x: 73.8, y: 42.0), control1: CGPoint(x: 79.6, y: 47.8), control2: CGPoint(x: 76.4, y: 44.8))
                        p.move(to: CGPoint(x: 93.4, y: 43.3)); p.addLine(to: CGPoint(x: 97.8, y: 40.8))
                        p.move(to: CGPoint(x: 94.4, y: 44.8)); p.addLine(to: CGPoint(x: 98.8, y: 44.2))
                        p.move(to: CGPoint(x: 93.8, y: 46.2)); p.addLine(to: CGPoint(x: 97.6, y: 47.6))
                    }.stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))
                )
                Path { p in
                    p.move(to: CGPoint(x: 101.0, y: 39.6)); p.addQuadCurve(to: CGPoint(x: 100.8, y: 48.8), control: CGPoint(x: 104.4, y: 44.2))
                    p.move(to: CGPoint(x: 103.8, y: 41.6)); p.addQuadCurve(to: CGPoint(x: 103.6, y: 46.8), control: CGPoint(x: 106.2, y: 44.2))
                }
                .stroke(pink, style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                .opacity(feelROp)
            }
            .rotationEffect(.degrees(armDeg), anchor: UnitPoint(x: 72.8 / 120.0, y: 39.4 / 164.0))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 45.6, y: 116.5)); p.addCurve(to: CGPoint(x: 48.6, y: 151.8), control1: CGPoint(x: 45.2, y: 127.8), control2: CGPoint(x: 47.0, y: 139.8))
                    p.move(to: CGPoint(x: 55.2, y: 116.5)); p.addCurve(to: CGPoint(x: 54.0, y: 151.8), control1: CGPoint(x: 56.2, y: 127.8), control2: CGPoint(x: 55.2, y: 139.8))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(Color.white, lineWidth: 1.45))
                    .overlay(Rectangle().fill(pink).frame(height: 1.2).padding(.horizontal, 1.2), alignment: .bottom)
                    .frame(width: 6.8, height: 5.6).position(x: 51.0, y: 154.6)
            }
            .offset(y: -leftStep * 2.4)
            .rotationEffect(.degrees(Double(leftStep) * 2.6), anchor: UnitPoint(x: 51.0 / 120.0, y: 116.0 / 164.0))

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 74.4, y: 116.5)); p.addCurve(to: CGPoint(x: 71.4, y: 151.8), control1: CGPoint(x: 74.8, y: 127.8), control2: CGPoint(x: 73.0, y: 139.8))
                    p.move(to: CGPoint(x: 64.8, y: 116.5)); p.addCurve(to: CGPoint(x: 66.0, y: 151.8), control1: CGPoint(x: 63.8, y: 127.8), control2: CGPoint(x: 64.8, y: 139.8))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(Color.white, lineWidth: 1.45))
                    .overlay(Rectangle().fill(pink).frame(height: 1.2).padding(.horizontal, 1.2), alignment: .bottom)
                    .frame(width: 6.8, height: 5.6).position(x: 69.0, y: 154.6)
            }
            .offset(y: -rightStep * 2.4)
            .rotationEffect(.degrees(Double(-rightStep) * 2.6), anchor: UnitPoint(x: 69.0 / 120.0, y: 116.0 / 164.0))
        }
        .compositingGroup().opacity(0.62)
    }

    private func bwLockedShiestyHead(t: Double, stumbleEnv: Double) -> some View {
        let headScan = sin((t / 2.4) * .pi * 2.0) * (7.2 + 3.0 * stumbleEnv)
        let lockSwing = sin((t / 0.60) * .pi * 2.0) * 8.0
        let mouthScale = CGFloat(0.92 + 0.24 * (0.5 + 0.5 * sin((t / 0.60) * .pi * 2.0)))
        let sw1 = (t.truncatingRemainder(dividingBy: 0.80)) / 0.80
        let sw2 = ((t + 0.40).truncatingRemainder(dividingBy: 0.80)) / 0.80
        let sw3 = ((t + 0.20).truncatingRemainder(dividingBy: 0.96)) / 0.96
        let maskPath = Path { p in
            p.move(to: CGPoint(x: 53.0, y: 23.6))
            p.addCurve(to: CGPoint(x: 67.0, y: 23.6), control1: CGPoint(x: 53.0, y: 15.2), control2: CGPoint(x: 67.0, y: 15.2))
            p.addCurve(to: CGPoint(x: 64.8, y: 34.8), control1: CGPoint(x: 67.0, y: 28.4), control2: CGPoint(x: 65.6, y: 31.6))
            p.addQuadCurve(to: CGPoint(x: 55.2, y: 34.8), control: CGPoint(x: 60.0, y: 36.6))
            p.addCurve(to: CGPoint(x: 53.0, y: 23.6), control1: CGPoint(x: 54.4, y: 31.6), control2: CGPoint(x: 53.0, y: 28.4))
            p.closeSubpath()
        }
        let collarPath = Path { p in
            p.move(to: CGPoint(x: 54.6, y: 33.0)); p.addQuadCurve(to: CGPoint(x: 65.4, y: 33.0), control: CGPoint(x: 60.0, y: 35.4))
            p.addLine(to: CGPoint(x: 65.8, y: 35.6)); p.addQuadCurve(to: CGPoint(x: 54.2, y: 35.6), control: CGPoint(x: 60.0, y: 38.0))
            p.closeSubpath()
        }

        return ZStack {
            maskPath.fill(Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 19.0 / 255.0))
            maskPath.stroke(Color.white, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 53.6, y: 22.8)); p.addQuadCurve(to: CGPoint(x: 66.4, y: 22.8), control: CGPoint(x: 60.0, y: 24.4))
                p.move(to: CGPoint(x: 54.6, y: 19.6)); p.addQuadCurve(to: CGPoint(x: 65.4, y: 19.6), control: CGPoint(x: 60.0, y: 18.2))
                p.move(to: CGPoint(x: 60.0, y: 16.0)); p.addLine(to: CGPoint(x: 60.0, y: 23.2))
            }
            .stroke(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))

            Ellipse().fill(pink.opacity(0.68)).frame(width: 4.0, height: 2.2).position(x: 56.2, y: 26.2)
            Ellipse().fill(pink.opacity(0.68)).frame(width: 4.0, height: 2.2).position(x: 63.8, y: 26.2)
            Ellipse().fill(Color(red: 36.0 / 255.0, green: 11.0 / 255.0, blue: 21.0 / 255.0))
                .overlay(Ellipse().stroke(pink, lineWidth: 1.15))
                .frame(width: 4.0, height: 3.2).scaleEffect(mouthScale).position(x: 60.0, y: 28.4)

            collarPath.fill(pink.opacity(0.45))
            collarPath.stroke(pink, style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
            RoundedRectangle(cornerRadius: 0.6).fill(darkFill).overlay(RoundedRectangle(cornerRadius: 0.6).stroke(Color.white, lineWidth: 1.0))
                .frame(width: 3.2, height: 2.6).position(x: 60.0, y: 35.3)

            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 66.2, y: 35.4)); p.addLine(to: CGPoint(x: 66.2, y: 34.2))
                    p.addCurve(to: CGPoint(x: 69.6, y: 34.2), control1: CGPoint(x: 66.2, y: 31.6), control2: CGPoint(x: 69.6, y: 31.6))
                    p.addLine(to: CGPoint(x: 69.6, y: 35.4))
                }.stroke(Color.white, style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.1).fill(Color(red: 20.0 / 255.0, green: 17.0 / 255.0, blue: 28.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 1.1).stroke(pink, lineWidth: 1.3))
                    .frame(width: 5.4, height: 4.8).position(x: 67.9, y: 37.6)
                Circle().fill(Color.white).frame(width: 1.7, height: 1.7).position(x: 67.9, y: 37.4)
            }
            .rotationEffect(.degrees(lockSwing), anchor: UnitPoint(x: 67.2 / 120.0, y: 34.5 / 164.0))

            Circle().fill(pink).frame(width: 2.6, height: 3.4)
                .position(x: 50.0 - CGFloat(sw1 * 10.0), y: 22.0 + CGFloat(sw1 * 12.0)).opacity(sin(sw1 * .pi))
            Circle().fill(pink).frame(width: 2.6, height: 3.4)
                .position(x: 70.0 + CGFloat(sw2 * 10.0), y: 21.0 + CGFloat(sw2 * 12.0)).opacity(sin(sw2 * .pi))
            Circle().fill(Color.white).frame(width: 2.2, height: 2.8)
                .position(x: 64.0 + CGFloat(sw3 * 5.0), y: 15.0 - CGFloat(sw3 * 9.0)).opacity(sin(sw3 * .pi))
        }
        .rotationEffect(.degrees(headScan), anchor: UnitPoint(x: 0.5, y: 33.0 / 164.0))
    }

    private func bwAnklePantsAndLace(waddlePhase: Double) -> some View {
        let sway = CGFloat(sin(waddlePhase))
        let lacePath = Path { p in
            p.move(to: CGPoint(x: 46.6, y: 132.4)); p.addQuadCurve(to: CGPoint(x: 73.4, y: 132.4), control: CGPoint(x: 60.0, y: 135.8))
            p.addCurve(to: CGPoint(x: 73.6, y: 139.2), control1: CGPoint(x: 74.6, y: 134.8), control2: CGPoint(x: 74.6, y: 137.4))
            p.addQuadCurve(to: CGPoint(x: 46.4, y: 139.2), control: CGPoint(x: 60.0, y: 142.0))
            p.addCurve(to: CGPoint(x: 46.6, y: 132.4), control1: CGPoint(x: 45.4, y: 137.4), control2: CGPoint(x: 45.4, y: 134.8))
            p.closeSubpath()
        }

        return ZStack {
            lacePath.fill(Color(red: 20.0 / 255.0, green: 17.0 / 255.0, blue: 28.0 / 255.0).opacity(0.94))
            lacePath.stroke(Color.white, style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
            Path { p in
                p.move(to: CGPoint(x: 47.2, y: 133.2))
                p.addQuadCurve(to: CGPoint(x: 53.6, y: 133.8), control: CGPoint(x: 50.4, y: 135.4))
                p.addQuadCurve(to: CGPoint(x: 60.0, y: 134.4), control: CGPoint(x: 56.8, y: 136.0))
                p.addQuadCurve(to: CGPoint(x: 66.4, y: 133.8), control: CGPoint(x: 63.2, y: 136.0))
                p.addQuadCurve(to: CGPoint(x: 72.8, y: 133.2), control: CGPoint(x: 69.6, y: 135.4))
            }.stroke(pink, style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
            Circle().fill(pink).frame(width: 2.7, height: 2.7).position(x: 60.0, y: 135.8)

            snugPooledPantsView(yTop: 137.0, showButton: true)
        }
        .offset(x: sway * 0.8, y: -abs(sway) * 0.5)
        .rotationEffect(.degrees(Double(sway) * 1.4), anchor: UnitPoint(x: 0.5, y: 143.0 / 164.0))
    }
    private func afroTwerkScene(t: Double) -> some View {
        let fast = (t / 0.42) * .pi * 2.0
        let bounce = CGFloat(-sin(fast))
        let side = CGFloat(cos(fast * 0.5))
        let gunPhase = (t / 1.26) * .pi * 2.0
        let gunJab = CGFloat(min(0, -sin(gunPhase))) * 3.4
        let gunTilt = Double(min(0, -sin(gunPhase))) * 4.5

        return ZStack {
            twerkBlockBackdrop(t: t)
            twerkCharacterGroup(t: t, bounce: bounce, side: side)
            twerkGunAndEffects(t: t, gunPhase: gunPhase, gunJab: gunJab, gunTilt: gunTilt)
        }
    }

    private func twerkBlockBackdrop(t: Double) -> some View {
        let crowdBobL = CGFloat(-abs(sin(t * 13.0))) * 3.8
        let crowdBobR = CGFloat(-abs(sin(t * 12.2 + 1.4))) * 3.8
        let winCoords: [(Double, Double)] = [(5.0, 22.0), (16.5, 25.0), (5.0, 42.0), (16.5, 45.0), (95.0, 26.0), (106.5, 23.0), (95.0, 46.0)]

        return ZStack {
            Path { p in
                p.move(to: CGPoint(x: 50, y: 6)); p.addLine(to: CGPoint(x: 70, y: 6))
                p.addLine(to: CGPoint(x: 90, y: 156)); p.addLine(to: CGPoint(x: 30, y: 156)); p.closeSubpath()
            }
            .fill(pink.opacity(0.20))

            Path { p in
                p.move(to: CGPoint(x: 1, y: 12)); p.addLine(to: CGPoint(x: 29, y: 20)); p.addLine(to: CGPoint(x: 29, y: 146))
                p.move(to: CGPoint(x: 1, y: 12)); p.addLine(to: CGPoint(x: 1, y: 146))
                p.move(to: CGPoint(x: 119, y: 14)); p.addLine(to: CGPoint(x: 91, y: 22)); p.addLine(to: CGPoint(x: 91, y: 146))
                p.move(to: CGPoint(x: 119, y: 14)); p.addLine(to: CGPoint(x: 119, y: 146))
                p.move(to: CGPoint(x: 1, y: 146)); p.addLine(to: CGPoint(x: 119, y: 146))
                p.move(to: CGPoint(x: 29, y: 146)); p.addLine(to: CGPoint(x: 6, y: 163))
                p.move(to: CGPoint(x: 91, y: 146)); p.addLine(to: CGPoint(x: 114, y: 163))
                p.move(to: CGPoint(x: 34, y: 6)); p.addLine(to: CGPoint(x: 74, y: 6))
            }
            .stroke(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1.1, lineCap: .round, lineJoin: .round))

            ForEach(0..<winCoords.count, id: \.self) { idx in
                let wx = CGFloat(winCoords[idx].0)
                let wy = CGFloat(winCoords[idx].1)
                ZStack {
                    RoundedRectangle(cornerRadius: 1.2)
                        .fill(pink.opacity(0.18))
                        .overlay(RoundedRectangle(cornerRadius: 1.2).stroke(pink.opacity(0.65), lineWidth: 0.95))
                        .frame(width: 8.5, height: 11.5)
                    Circle().fill(darkFill).overlay(Circle().stroke(Color.white.opacity(0.76), lineWidth: 0.9))
                        .frame(width: 3.6, height: 3.6).offset(y: 0.4)
                    Path { p in
                        p.move(to: CGPoint(x: 1.2, y: 11.2))
                        p.addQuadCurve(to: CGPoint(x: 7.3, y: 11.2), control: CGPoint(x: 4.25, y: 7.4))
                    }
                    .stroke(Color.white.opacity(0.72), lineWidth: 0.95)
                    .frame(width: 8.5, height: 11.5)
                }
                .position(x: wx + 4.25, y: wy + 5.75)
            }

            twerkSideCrowd(isLeft: true).offset(x: 2.0, y: crowdBobL)
            twerkSideCrowd(isLeft: false).offset(x: -1.8, y: crowdBobR)
        }
    }

    private func twerkSideCrowd(isLeft: Bool) -> some View {
        let backX: CGFloat = isLeft ? 24.5 : 95.5
        let backY: CGFloat = isLeft ? 74.0 : 76.0
        let frontX: CGFloat = isLeft ? 11.5 : 109.0
        let frontY: CGFloat = isLeft ? 78.0 : 82.0
        let phoneX: CGFloat = isLeft ? 24.4 : 96.2
        let phoneY: CGFloat = isLeft ? 90.0 : 94.0
        let phoneTilt: Double = isLeft ? 14.0 : -14.0
        let frontBody = Path { p in
            if isLeft {
                p.move(to: CGPoint(x: 4.5, y: 86)); p.addQuadCurve(to: CGPoint(x: 18.0, y: 86), control: CGPoint(x: 11.2, y: 83))
                p.addLine(to: CGPoint(x: 23.2, y: 92.5)); p.addLine(to: CGPoint(x: 17.5, y: 98)); p.addLine(to: CGPoint(x: 17.2, y: 150))
                p.addLine(to: CGPoint(x: 12.2, y: 150)); p.addLine(to: CGPoint(x: 11.0, y: 118)); p.addLine(to: CGPoint(x: 9.8, y: 150))
                p.addLine(to: CGPoint(x: 5.0, y: 150)); p.closeSubpath()
            } else {
                p.move(to: CGPoint(x: 115.5, y: 90)); p.addQuadCurve(to: CGPoint(x: 102.0, y: 90), control: CGPoint(x: 108.8, y: 87))
                p.addLine(to: CGPoint(x: 97.2, y: 96.5)); p.addLine(to: CGPoint(x: 102.6, y: 102)); p.addLine(to: CGPoint(x: 103.0, y: 150))
                p.addLine(to: CGPoint(x: 108.0, y: 150)); p.addLine(to: CGPoint(x: 109.2, y: 120)); p.addLine(to: CGPoint(x: 110.4, y: 150))
                p.addLine(to: CGPoint(x: 115.2, y: 150)); p.closeSubpath()
            }
        }

        return ZStack {
            Circle().fill(darkFill).overlay(Circle().stroke(Color(white: 0.82), lineWidth: 1.15))
                .frame(width: 6.4, height: 6.4).position(x: backX, y: backY)
            Path { p in
                p.move(to: CGPoint(x: backX - 4.5, y: backY + 6.0))
                p.addQuadCurve(to: CGPoint(x: backX + 4.5, y: backY + 6.0), control: CGPoint(x: backX, y: backY + 3.8))
                p.addLine(to: CGPoint(x: backX + 3.5, y: 138))
                p.move(to: CGPoint(x: backX - 4.5, y: backY + 6.0)); p.addLine(to: CGPoint(x: backX - 3.5, y: 138))
            }
            .stroke(Color(white: 0.80), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))

            Circle().fill(darkFill).overlay(Circle().stroke(Color.white, lineWidth: 1.35))
                .frame(width: 8.2, height: 8.2).position(x: frontX, y: frontY)
            frontBody.fill(darkFill.opacity(0.84))
            frontBody.stroke(Color.white, style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
            RoundedRectangle(cornerRadius: 0.9)
                .fill(pink.opacity(0.45))
                .overlay(RoundedRectangle(cornerRadius: 0.9).stroke(pink, lineWidth: 1.15))
                .frame(width: 4.0, height: 6.8)
                .rotationEffect(.degrees(phoneTilt))
                .position(x: phoneX, y: phoneY)
        }
        .compositingGroup().opacity(0.48)
    }

    private func twerkCharacterGroup(t: Double, bounce: CGFloat, side: CGFloat) -> some View {
        let hipY = bounce * 4.4 - 0.8
        let hipX = side * 1.4
        let hipSX = 1.0 - bounce * 0.055
        let hipSY = 1.0 + bounce * 0.075
        let hipDeg = Double(side) * 3.0
        let upperBounce = CGFloat(-sin(t / 0.42 * .pi * 2.0 - 0.45))
        let upperY = upperBounce * 1.9
        let afroDeg = Double(cos(t / 0.42 * .pi - 0.6)) * 3.6
        let afroSY = 1.0 + Double(upperBounce) * 0.05
        let sw1 = (t.truncatingRemainder(dividingBy: 0.84)) / 0.84
        let sw2 = ((t + 0.42).truncatingRemainder(dividingBy: 0.84)) / 0.84

        return ZStack {
            twerkLegsAndPool(bounce: bounce, side: side)
            twerkUpperAndAfro(upperY: upperY, afroDeg: afroDeg, afroSY: afroSY, side: side)
            twerkHipsAndGlutes(hipX: hipX, hipY: hipY, hipSX: hipSX, hipSY: hipSY, hipDeg: hipDeg, bounce: bounce)

            Circle().fill(pink).frame(width: 2.6, height: 3.4)
                .position(x: 41.0 - CGFloat(sw1 * 7.0), y: 26.0 + CGFloat(sw1 * 10.0))
                .opacity(sin(sw1 * .pi))
            Circle().fill(pink).frame(width: 2.6, height: 3.4)
                .position(x: 79.0 + CGFloat(sw2 * 7.0), y: 26.0 + CGFloat(sw2 * 10.0))
                .opacity(sin(sw2 * .pi))
        }
        .offset(x: 0.0)
    }

    private func twerkLegsAndPool(bounce: CGFloat, side: CGFloat) -> some View {
        let legFlexY = 1.0 - bounce * 0.048
        let leftLegFill = Path { p in
            p.move(to: CGPoint(x: 43.2, y: 101.0))
            p.addCurve(to: CGPoint(x: 43.2, y: 125.0), control1: CGPoint(x: 42.4, y: 108.5), control2: CGPoint(x: 42.2, y: 116.5))
            p.addCurve(to: CGPoint(x: 47.4, y: 149.5), control1: CGPoint(x: 44.2, y: 133.5), control2: CGPoint(x: 46.0, y: 142.0))
            p.addLine(to: CGPoint(x: 53.6, y: 149.5))
            p.addCurve(to: CGPoint(x: 55.0, y: 116.0), control1: CGPoint(x: 54.8, y: 140.0), control2: CGPoint(x: 55.6, y: 128.0))
            p.addCurve(to: CGPoint(x: 54.6, y: 101.0), control1: CGPoint(x: 54.6, y: 110.0), control2: CGPoint(x: 54.4, y: 105.0))
            p.closeSubpath()
        }
        let rightLegFill = Path { p in
            p.move(to: CGPoint(x: 76.8, y: 101.0))
            p.addCurve(to: CGPoint(x: 76.8, y: 125.0), control1: CGPoint(x: 77.6, y: 108.5), control2: CGPoint(x: 77.8, y: 116.5))
            p.addCurve(to: CGPoint(x: 72.6, y: 149.5), control1: CGPoint(x: 75.8, y: 133.5), control2: CGPoint(x: 74.0, y: 142.0))
            p.addLine(to: CGPoint(x: 66.4, y: 149.5))
            p.addCurve(to: CGPoint(x: 65.0, y: 116.0), control1: CGPoint(x: 65.2, y: 140.0), control2: CGPoint(x: 64.4, y: 128.0))
            p.addCurve(to: CGPoint(x: 65.4, y: 101.0), control1: CGPoint(x: 65.4, y: 110.0), control2: CGPoint(x: 65.6, y: 105.0))
            p.closeSubpath()
        }
        return ZStack {
            ZStack {
                leftLegFill.fill(darkFill)
                rightLegFill.fill(darkFill)
                Path { p in
                    p.move(to: CGPoint(x: 43.2, y: 101.0))
                    p.addCurve(to: CGPoint(x: 43.2, y: 125.0), control1: CGPoint(x: 42.4, y: 108.5), control2: CGPoint(x: 42.2, y: 116.5))
                    p.addCurve(to: CGPoint(x: 47.4, y: 149.5), control1: CGPoint(x: 44.2, y: 133.5), control2: CGPoint(x: 46.0, y: 142.0))
                    p.move(to: CGPoint(x: 76.8, y: 101.0))
                    p.addCurve(to: CGPoint(x: 76.8, y: 125.0), control1: CGPoint(x: 77.6, y: 108.5), control2: CGPoint(x: 77.8, y: 116.5))
                    p.addCurve(to: CGPoint(x: 72.6, y: 149.5), control1: CGPoint(x: 75.8, y: 133.5), control2: CGPoint(x: 74.0, y: 142.0))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 54.6, y: 101.0))
                    p.addCurve(to: CGPoint(x: 55.2, y: 125.5), control1: CGPoint(x: 54.4, y: 108.5), control2: CGPoint(x: 55.2, y: 117.0))
                    p.addCurve(to: CGPoint(x: 53.6, y: 149.5), control1: CGPoint(x: 55.2, y: 134.0), control2: CGPoint(x: 54.4, y: 142.0))
                    p.move(to: CGPoint(x: 65.4, y: 101.0))
                    p.addCurve(to: CGPoint(x: 64.8, y: 125.5), control1: CGPoint(x: 65.6, y: 108.5), control2: CGPoint(x: 64.8, y: 117.0))
                    p.addCurve(to: CGPoint(x: 66.4, y: 149.5), control1: CGPoint(x: 64.8, y: 134.0), control2: CGPoint(x: 65.6, y: 142.0))
                }
                .stroke(Color(white: 0.80), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                Path { p in
                    p.move(to: CGPoint(x: 45.8, y: 116.8)); p.addQuadCurve(to: CGPoint(x: 52.4, y: 116.6), control: CGPoint(x: 49.2, y: 118.2))
                    p.move(to: CGPoint(x: 67.6, y: 116.6)); p.addQuadCurve(to: CGPoint(x: 74.2, y: 116.8), control: CGPoint(x: 70.8, y: 118.2))
                }
                .stroke(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(Color.white, lineWidth: 1.45))
                    .overlay(Rectangle().fill(pink).frame(height: 1.2).padding(.horizontal, 1.2), alignment: .bottom)
                    .frame(width: 7.0, height: 5.4).position(x: 50.5, y: 152.2)
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 1.6).stroke(Color.white, lineWidth: 1.45))
                    .overlay(Rectangle().fill(pink).frame(height: 1.2).padding(.horizontal, 1.2), alignment: .bottom)
                    .frame(width: 7.0, height: 5.4).position(x: 69.5, y: 152.2)
            }
            .compositingGroup().opacity(0.60)
            .scaleEffect(x: 1.0, y: legFlexY, anchor: UnitPoint(x: 0.5, y: 150.0 / 164.0))
            .offset(x: side * 0.45)

            snugPooledPantsView(yTop: 135.8, showButton: false)
                .offset(x: side * 0.6, y: -bounce * 0.7)
        }
    }
    private func twerkUpperAndAfro(upperY: CGFloat, afroDeg: Double, afroSY: Double, side: CGFloat) -> some View {
        let afro = Path { p in
            p.move(to: CGPoint(x: 49.0, y: 37.5))
            p.addCurve(to: CGPoint(x: 41.8, y: 30.2), control1: CGPoint(x: 42.6, y: 37.4), control2: CGPoint(x: 39.8, y: 33.8))
            p.addCurve(to: CGPoint(x: 46.2, y: 20.6), control1: CGPoint(x: 39.4, y: 25.6), control2: CGPoint(x: 42.0, y: 21.4))
            p.addCurve(to: CGPoint(x: 56.0, y: 16.4), control1: CGPoint(x: 47.8, y: 17.0), control2: CGPoint(x: 52.2, y: 15.4))
            p.addCurve(to: CGPoint(x: 66.2, y: 17.6), control1: CGPoint(x: 59.8, y: 14.8), control2: CGPoint(x: 64.0, y: 15.4))
            p.addCurve(to: CGPoint(x: 75.6, y: 23.8), control1: CGPoint(x: 70.8, y: 16.8), control2: CGPoint(x: 75.0, y: 19.8))
            p.addCurve(to: CGPoint(x: 77.2, y: 33.4), control1: CGPoint(x: 79.0, y: 26.6), control2: CGPoint(x: 79.6, y: 30.8))
            p.addCurve(to: CGPoint(x: 71.0, y: 38.0), control1: CGPoint(x: 77.4, y: 36.8), control2: CGPoint(x: 74.4, y: 38.4))
            p.closeSubpath()
        }
        let braBack = Path { p in
            p.move(to: CGPoint(x: 47.0, y: 54.4)); p.addQuadCurve(to: CGPoint(x: 73.0, y: 54.4), control: CGPoint(x: 60, y: 56.6))
            p.addLine(to: CGPoint(x: 72.4, y: 58.6)); p.addQuadCurve(to: CGPoint(x: 47.6, y: 58.6), control: CGPoint(x: 60, y: 60.6)); p.closeSubpath()
        }

        return ZStack {
            ZStack {
                Path { p in
                    p.move(to: CGPoint(x: 57.0, y: 40.0))
                    p.addCurve(to: CGPoint(x: 45.2, y: 45.6), control1: CGPoint(x: 54.4, y: 42.4), control2: CGPoint(x: 50.0, y: 44.0))
                    p.addCurve(to: CGPoint(x: 34.4, y: 68.5), control1: CGPoint(x: 39.2, y: 50.2), control2: CGPoint(x: 35.0, y: 59.5))
                    p.addCurve(to: CGPoint(x: 39.6, y: 98.5), control1: CGPoint(x: 33.8, y: 78.0), control2: CGPoint(x: 36.2, y: 89.0))
                    p.move(to: CGPoint(x: 46.8, y: 51.8))
                    p.addCurve(to: CGPoint(x: 39.8, y: 69.0), control1: CGPoint(x: 43.2, y: 57.2), control2: CGPoint(x: 40.4, y: 63.2))
                    p.addCurve(to: CGPoint(x: 43.0, y: 94.0), control1: CGPoint(x: 39.2, y: 77.0), control2: CGPoint(x: 40.8, y: 86.2))
                    p.move(to: CGPoint(x: 46.4, y: 51.4))
                    p.addCurve(to: CGPoint(x: 49.0, y: 71.0), control1: CGPoint(x: 47.4, y: 58.2), control2: CGPoint(x: 49.0, y: 65.0))

                    p.move(to: CGPoint(x: 63.0, y: 40.0))
                    p.addCurve(to: CGPoint(x: 74.8, y: 45.6), control1: CGPoint(x: 65.6, y: 42.4), control2: CGPoint(x: 70.0, y: 44.0))
                    p.addCurve(to: CGPoint(x: 85.6, y: 68.5), control1: CGPoint(x: 80.8, y: 50.2), control2: CGPoint(x: 85.0, y: 59.5))
                    p.addCurve(to: CGPoint(x: 80.4, y: 98.5), control1: CGPoint(x: 86.2, y: 78.0), control2: CGPoint(x: 83.8, y: 89.0))
                    p.move(to: CGPoint(x: 73.2, y: 51.8))
                    p.addCurve(to: CGPoint(x: 80.2, y: 69.0), control1: CGPoint(x: 76.8, y: 57.2), control2: CGPoint(x: 79.6, y: 63.2))
                    p.addCurve(to: CGPoint(x: 77.0, y: 94.0), control1: CGPoint(x: 80.8, y: 77.0), control2: CGPoint(x: 79.2, y: 86.2))
                    p.move(to: CGPoint(x: 73.6, y: 51.4))
                    p.addCurve(to: CGPoint(x: 71.0, y: 71.0), control1: CGPoint(x: 72.6, y: 58.2), control2: CGPoint(x: 71.0, y: 65.0))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.95, lineCap: .round, lineJoin: .round))

                Path { p in p.move(to: CGPoint(x: 60.0, y: 44.0)); p.addLine(to: CGPoint(x: 60.0, y: 72.0)) }
                    .stroke(Color.white.opacity(0.36), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))

                ZStack {
                    afro.fill(darkFill.opacity(0.94))
                    afro.stroke(Color.white, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 46.6, y: 25.6)); p.addQuadCurve(to: CGPoint(x: 51.8, y: 22.8), control: CGPoint(x: 47.8, y: 22.0))
                        p.move(to: CGPoint(x: 57.4, y: 20.4)); p.addQuadCurve(to: CGPoint(x: 63.6, y: 20.8), control: CGPoint(x: 60.5, y: 18.0))
                        p.move(to: CGPoint(x: 68.8, y: 23.6)); p.addQuadCurve(to: CGPoint(x: 73.2, y: 27.2), control: CGPoint(x: 72.4, y: 23.4))
                        p.move(to: CGPoint(x: 45.0, y: 31.6)); p.addQuadCurve(to: CGPoint(x: 48.2, y: 34.0), control: CGPoint(x: 44.8, y: 34.0))
                        p.move(to: CGPoint(x: 74.2, y: 31.6)); p.addQuadCurve(to: CGPoint(x: 71.2, y: 34.0), control: CGPoint(x: 74.4, y: 34.0))
                    }
                    .stroke(Color(white: 0.86), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
                }
                .scaleEffect(x: CGFloat(1.0 / afroSY), y: CGFloat(afroSY), anchor: UnitPoint(x: 0.5, y: 30.0 / 164.0))
                .rotationEffect(.degrees(afroDeg), anchor: UnitPoint(x: 0.5, y: 30.0 / 164.0))
            }
            .compositingGroup().opacity(0.62)

            Circle().stroke(pink, lineWidth: 1.2).frame(width: 4.4, height: 4.4).position(x: 51.8, y: 38.8)
            Circle().stroke(pink, lineWidth: 1.2).frame(width: 4.4, height: 4.4).position(x: 68.2, y: 38.8)
            Path { p in
                p.move(to: CGPoint(x: 50.2, y: 44.0)); p.addLine(to: CGPoint(x: 51.4, y: 54.6))
                p.move(to: CGPoint(x: 69.8, y: 44.0)); p.addLine(to: CGPoint(x: 68.6, y: 54.6))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            braBack.fill(darkFill.opacity(0.92))
            braBack.fill(pink.opacity(0.34))
            braBack.stroke(pink, style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round))
            RoundedRectangle(cornerRadius: 0.8).fill(darkFill).overlay(RoundedRectangle(cornerRadius: 0.8).stroke(Color.white, lineWidth: 1.05))
                .frame(width: 3.6, height: 4.0).position(x: 60, y: 57.4)
        }
        .offset(y: upperY)
        .rotationEffect(.degrees(Double(-side) * 1.6), anchor: UnitPoint(x: 0.5, y: 70.0 / 164.0))
    }

    private func twerkHipsAndGlutes(hipX: CGFloat, hipY: CGFloat, hipSX: CGFloat, hipSY: CGFloat, hipDeg: Double, bounce: CGFloat) -> some View {
        let shakeLOp = 0.22 + 0.78 * max(0.0, Double(-bounce))
        let shakeROp = 0.22 + 0.78 * max(0.0, Double(bounce))
        let gluteFill = Path { p in
            p.move(to: CGPoint(x: 49.0, y: 70.0))
            p.addCurve(to: CGPoint(x: 35.5, y: 85.0), control1: CGPoint(x: 42.5, y: 73.2), control2: CGPoint(x: 35.5, y: 78.5))
            p.addCurve(to: CGPoint(x: 42.6, y: 113.5), control1: CGPoint(x: 35.5, y: 96.0), control2: CGPoint(x: 39.2, y: 105.0))
            p.addLine(to: CGPoint(x: 54.4, y: 113.5))
            p.addCurve(to: CGPoint(x: 60.0, y: 97.5), control1: CGPoint(x: 55.6, y: 106.0), control2: CGPoint(x: 58.2, y: 100.5))
            p.addCurve(to: CGPoint(x: 65.6, y: 113.5), control1: CGPoint(x: 61.8, y: 100.5), control2: CGPoint(x: 64.4, y: 106.0))
            p.addLine(to: CGPoint(x: 77.4, y: 113.5))
            p.addCurve(to: CGPoint(x: 84.5, y: 85.0), control1: CGPoint(x: 80.8, y: 105.0), control2: CGPoint(x: 84.5, y: 96.0))
            p.addCurve(to: CGPoint(x: 71.0, y: 70.0), control1: CGPoint(x: 84.5, y: 78.5), control2: CGPoint(x: 77.5, y: 73.2))
            p.closeSubpath()
        }
        return ZStack {
            ZStack {
                ZStack {
                    gluteFill.fill(darkFill.opacity(0.92))
                    Path { p in
                        p.move(to: CGPoint(x: 49.0, y: 70.0))
                        p.addCurve(to: CGPoint(x: 35.5, y: 85.0), control1: CGPoint(x: 42.5, y: 73.2), control2: CGPoint(x: 35.5, y: 78.5))
                        p.addCurve(to: CGPoint(x: 42.6, y: 113.5), control1: CGPoint(x: 35.5, y: 96.0), control2: CGPoint(x: 39.2, y: 105.0))
                        p.move(to: CGPoint(x: 71.0, y: 70.0))
                        p.addCurve(to: CGPoint(x: 84.5, y: 85.0), control1: CGPoint(x: 77.5, y: 73.2), control2: CGPoint(x: 84.5, y: 78.5))
                        p.addCurve(to: CGPoint(x: 77.4, y: 113.5), control1: CGPoint(x: 84.5, y: 96.0), control2: CGPoint(x: 80.8, y: 105.0))
                        p.move(to: CGPoint(x: 37.8, y: 91.5))
                        p.addCurve(to: CGPoint(x: 60.0, y: 95.6), control1: CGPoint(x: 40.4, y: 101.6), control2: CGPoint(x: 52.8, y: 102.2))
                        p.move(to: CGPoint(x: 82.2, y: 91.5))
                        p.addCurve(to: CGPoint(x: 60.0, y: 95.6), control1: CGPoint(x: 79.6, y: 101.6), control2: CGPoint(x: 67.2, y: 102.2))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.25, lineCap: .round, lineJoin: .round))
                    Circle().fill(Color(white: 0.9)).frame(width: 1.7, height: 1.7).position(x: 55.4, y: 72.2)
                    Circle().fill(Color(white: 0.9)).frame(width: 1.7, height: 1.7).position(x: 64.6, y: 72.2)
                    Path { p in
                        p.move(to: CGPoint(x: 60, y: 76.5)); p.addLine(to: CGPoint(x: 60, y: 95.6))
                        p.move(to: CGPoint(x: 58.2, y: 97.8)); p.addCurve(to: CGPoint(x: 54.4, y: 113.5), control1: CGPoint(x: 56.2, y: 103.5), control2: CGPoint(x: 54.8, y: 108.8))
                        p.move(to: CGPoint(x: 61.8, y: 97.8)); p.addCurve(to: CGPoint(x: 65.6, y: 113.5), control1: CGPoint(x: 63.8, y: 103.5), control2: CGPoint(x: 65.2, y: 108.8))
                    }
                    .stroke(Color(white: 0.86), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                    Capsule().fill(darkFill).overlay(Capsule().stroke(Color.white, lineWidth: 1.45))
                        .frame(width: 5.2, height: 7.4).rotationEffect(.degrees(-14)).position(x: 41.2, y: 99.5)
                    Capsule().fill(darkFill).overlay(Capsule().stroke(Color.white, lineWidth: 1.45))
                        .frame(width: 5.2, height: 7.4).rotationEffect(.degrees(14)).position(x: 78.8, y: 99.5)
                }
                .compositingGroup().opacity(0.66)
            }
            .scaleEffect(x: hipSX, y: hipSY, anchor: UnitPoint(x: 0.5, y: 92.0 / 164.0))
            .rotationEffect(.degrees(hipDeg), anchor: UnitPoint(x: 0.5, y: 92.0 / 164.0))
            .offset(x: hipX, y: hipY)

            Path { p in
                p.move(to: CGPoint(x: 32.5, y: 80.5)); p.addQuadCurve(to: CGPoint(x: 32.5, y: 93.5), control: CGPoint(x: 28.5, y: 87.0))
                p.move(to: CGPoint(x: 29.0, y: 82.5)); p.addQuadCurve(to: CGPoint(x: 29.0, y: 91.5), control: CGPoint(x: 26.2, y: 87.0))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
            .offset(x: -1.8 * max(0, -bounce), y: bounce * 2.0)
            .opacity(shakeLOp)

            Path { p in
                p.move(to: CGPoint(x: 87.5, y: 80.5)); p.addQuadCurve(to: CGPoint(x: 87.5, y: 93.5), control: CGPoint(x: 91.5, y: 87.0))
                p.move(to: CGPoint(x: 91.0, y: 82.5)); p.addQuadCurve(to: CGPoint(x: 91.0, y: 91.5), control: CGPoint(x: 93.8, y: 87.0))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
            .offset(x: 1.8 * max(0, bounce), y: -bounce * 2.0)
            .opacity(shakeROp)
        }
    }
    private func twerkGunAndEffects(t: Double, gunPhase: Double, gunJab: CGFloat, gunTilt: Double) -> some View {
        let f1p = (t.truncatingRemainder(dividingBy: 1.4)) / 1.4
        let f2p = ((t + 0.65).truncatingRemainder(dividingBy: 1.6)) / 1.6
        let f3p = ((t + 1.10).truncatingRemainder(dividingBy: 1.8)) / 1.8
        let f1 = (f1p > 0.14 && f1p < 0.36) ? sin(((f1p - 0.14) / 0.22) * .pi) : 0.0
        let f2 = (f2p > 0.14 && f2p < 0.36) ? sin(((f2p - 0.14) / 0.22) * .pi) : 0.0
        let f3 = (f3p > 0.14 && f3p < 0.36) ? sin(((f3p - 0.14) / 0.22) * .pi) : 0.0
        let ha1 = (t.truncatingRemainder(dividingBy: 1.26)) / 1.26
        let ha2 = ((t + 0.63).truncatingRemainder(dividingBy: 1.26)) / 1.26
        let gunBody = Path { p in
            p.move(to: CGPoint(x: 93, y: 42)); p.addLine(to: CGPoint(x: 114, y: 42))
            p.addLine(to: CGPoint(x: 114, y: 48.5)); p.addLine(to: CGPoint(x: 108.5, y: 48.5))
            p.addLine(to: CGPoint(x: 111.5, y: 58)); p.addLine(to: CGPoint(x: 105.5, y: 58))
            p.addLine(to: CGPoint(x: 103.0, y: 48.5)); p.addLine(to: CGPoint(x: 93, y: 48.5))
            p.closeSubpath()
        }

        return ZStack {
            Path { p in p.move(to: CGPoint(x: 97, y: 45)); p.addLine(to: CGPoint(x: 83, y: 45)) }
                .stroke(pink.opacity(0.65 + 0.30 * abs(sin(gunPhase))), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, dash: [3, 3]))

            ZStack {
                gunBody.fill(darkFill)
                gunBody.stroke(pink, style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))
                Path { p in
                    p.move(to: CGPoint(x: 95, y: 44.5)); p.addLine(to: CGPoint(x: 110, y: 44.5))
                    p.move(to: CGPoint(x: 100.5, y: 48.5)); p.addQuadCurve(to: CGPoint(x: 104.5, y: 52.5), control: CGPoint(x: 100.5, y: 52.5))
                }
                .stroke(Color.white.opacity(0.75), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))
                RoundedRectangle(cornerRadius: 2.2).fill(darkFill)
                    .overlay(RoundedRectangle(cornerRadius: 2.2).stroke(Color.white.opacity(0.85), lineWidth: 1.35))
                    .frame(width: 11, height: 8.5).position(x: 113.5, y: 53.0)
            }
            .offset(x: gunJab + 5.0)
            .rotationEffect(.degrees(gunTilt), anchor: UnitPoint(x: 116.0 / 120.0, y: 48.0 / 164.0))

            Text("HA").font(.system(size: 6.2, weight: .black, design: .rounded)).foregroundStyle(pink)
                .position(x: 18, y: 74 - CGFloat(ha1 * 12.0)).opacity(sin(ha1 * .pi))
            Text("HA").font(.system(size: 6.2, weight: .black, design: .rounded)).foregroundStyle(.white)
                .position(x: 102, y: 76 - CGFloat(ha2 * 12.0)).opacity(sin(ha2 * .pi))

            Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .position(x: 24, y: 88).scaleEffect(0.3 + 0.85 * f1).opacity(f1)
            Image(systemName: "sparkle").font(.system(size: 11, weight: .bold)).foregroundStyle(pink)
                .position(x: 96, y: 92).scaleEffect(0.3 + 0.85 * f2).opacity(f2)
            Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                .position(x: 18, y: 42).scaleEffect(0.3 + 0.8 * f3).opacity(f3)
        }
    }
    private func cartScene(t: Double) -> some View {
        let c = (t.truncatingRemainder(dividingBy: 3.6)) / 3.6
        let ya = evaluateYank(cycle: c, start: 0.13)
        let phase = (t / 1.1) * .pi * 2.0
        let sway = CGFloat(cos(phase)) * ya.afterEnv
        let leftLift = max(0, sway)
        let rightLift = max(0, -sway)
        let wheelDeg = (t / 0.55) * 360.0

        return ZStack {
            Path { p in p.move(to: CGPoint(x: 42, y: 7)); p.addLine(to: CGPoint(x: 78, y: 7)) }
                .stroke(pink.opacity(0.45), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 18, y: 146)); p.addLine(to: CGPoint(x: 102, y: 146))
                p.move(to: CGPoint(x: 34, y: 146)); p.addLine(to: CGPoint(x: 10, y: 162))
                p.move(to: CGPoint(x: 86, y: 146)); p.addLine(to: CGPoint(x: 110, y: 162))
            }
            .stroke(Color.white.opacity(0.28), lineWidth: 1.1)
            ForEach(0..<2, id: \.self) { idx in
                let p = ((t / 1.1) + Double(idx) * 0.5).truncatingRemainder(dividingBy: 1.0)
                let y = CGFloat(160.0 - p * 16.0)
                let hw = CGFloat(44.0 - p * 20.0)
                let op = min(1.0, p * 4.0) * min(1.0, (1.0 - p) * 4.0) * 0.55
                Path { path in path.move(to: CGPoint(x: 60 - hw, y: y)); path.addLine(to: CGPoint(x: 60 + hw, y: y)) }
                    .stroke(idx == 0 ? Color.white.opacity(op) : pink.opacity(op), lineWidth: 1.1)
            }

            yankStreaksView(ya)

            ZStack {
                ZStack {
                    Ellipse().fill(darkFill.opacity(0.72)).overlay(Ellipse().stroke(Color.white, lineWidth: 1.9))
                        .frame(width: 10.8, height: 14.0).position(x: 60, y: 24.8)
                    Path { p in
                        p.move(to: CGPoint(x: 57.2, y: 31.6))
                        p.addCurve(to: CGPoint(x: 46.8, y: 36.2), control1: CGPoint(x: 55.2, y: 34.4), control2: CGPoint(x: 51.6, y: 35.6))
                        p.addCurve(to: CGPoint(x: 37.8, y: 68.0), control1: CGPoint(x: 41.8, y: 44.0), control2: CGPoint(x: 38.4, y: 55.6))
                        p.addLine(to: CGPoint(x: 42.4, y: 68.0))
                        p.addCurve(to: CGPoint(x: 47.0, y: 43.4), control1: CGPoint(x: 43.2, y: 58.8), control2: CGPoint(x: 45.2, y: 50.2))
                        p.addCurve(to: CGPoint(x: 50.4, y: 67.5), control1: CGPoint(x: 47.8, y: 51.6), control2: CGPoint(x: 50.6, y: 60.2))
                        p.addCurve(to: CGPoint(x: 38.0, y: 87.0), control1: CGPoint(x: 45.2, y: 73.6), control2: CGPoint(x: 38.0, y: 79.4))
                        p.addCurve(to: CGPoint(x: 45.6, y: 114.6), control1: CGPoint(x: 38.0, y: 96.8), control2: CGPoint(x: 41.6, y: 106.2))

                        p.move(to: CGPoint(x: 62.8, y: 31.6))
                        p.addCurve(to: CGPoint(x: 73.2, y: 36.2), control1: CGPoint(x: 64.8, y: 34.4), control2: CGPoint(x: 68.4, y: 35.6))
                        p.addCurve(to: CGPoint(x: 82.2, y: 68.0), control1: CGPoint(x: 78.2, y: 44.0), control2: CGPoint(x: 81.6, y: 55.6))
                        p.addLine(to: CGPoint(x: 77.6, y: 68.0))
                        p.addCurve(to: CGPoint(x: 73.0, y: 43.4), control1: CGPoint(x: 76.8, y: 58.8), control2: CGPoint(x: 74.8, y: 50.2))
                        p.addCurve(to: CGPoint(x: 69.6, y: 67.5), control1: CGPoint(x: 72.2, y: 51.6), control2: CGPoint(x: 69.4, y: 60.2))
                        p.addCurve(to: CGPoint(x: 82.0, y: 87.0), control1: CGPoint(x: 74.8, y: 73.6), control2: CGPoint(x: 82.0, y: 79.4))
                        p.addCurve(to: CGPoint(x: 74.4, y: 114.6), control1: CGPoint(x: 82.0, y: 96.8), control2: CGPoint(x: 78.4, y: 106.2))
                    }
                    .stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))
                    Path { p in
                        p.move(to: CGPoint(x: 50.5, y: 79.2)); p.addCurve(to: CGPoint(x: 58.2, y: 91.0), control1: CGPoint(x: 53.4, y: 83.4), control2: CGPoint(x: 55.8, y: 87.2))
                        p.move(to: CGPoint(x: 69.5, y: 79.2)); p.addCurve(to: CGPoint(x: 61.8, y: 91.0), control1: CGPoint(x: 66.6, y: 83.4), control2: CGPoint(x: 64.2, y: 87.2))
                        p.move(to: CGPoint(x: 58.2, y: 91.0)); p.addCurve(to: CGPoint(x: 55.2, y: 114.6), control1: CGPoint(x: 56.2, y: 100.2), control2: CGPoint(x: 55.4, y: 108.2))
                        p.move(to: CGPoint(x: 61.8, y: 91.0)); p.addCurve(to: CGPoint(x: 64.8, y: 114.6), control1: CGPoint(x: 63.8, y: 100.2), control2: CGPoint(x: 64.6, y: 108.2))
                    }
                    .stroke(Color(white: 0.84), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

                    lowerLegView(isLeft: true, kneeY: 114.6, footY: 149.2)
                        .offset(x: leftLift * 1.1, y: -leftLift * 2.8)
                        .rotationEffect(.degrees(Double(-leftLift) * 4.0), anchor: UnitPoint(x: 51.0 / 120.0, y: 114.0 / 164.0))
                    lowerLegView(isLeft: false, kneeY: 114.6, footY: 149.2)
                        .offset(x: -rightLift * 1.1, y: -rightLift * 2.8)
                        .rotationEffect(.degrees(Double(rightLift) * 4.0), anchor: UnitPoint(x: 69.0 / 120.0, y: 114.0 / 164.0))
                }
                .compositingGroup().opacity(0.54)

                cheekBlushView(y: 26.4, opacity: ya.blushOpacity)
                let hBraJiggle = -abs(sway) * 1.5 * ya.afterEnv + ya.startleJump * 0.65
                skimpyBraView(yShift: 0)
                    .scaleEffect(x: 1.0 - hBraJiggle * 0.025, y: 1.0 + hBraJiggle * 0.034, anchor: UnitPoint(x: 0.5, y: 50.0 / 164.0))
                    .offset(x: -sway * 0.85, y: hBraJiggle)
                pantsAndHandsView(ya, sway: sway, yShift: -1, poolYShift: -2, isRear: false)
            }
            .offset(x: -sway * 2.0, y: ya.startleJump - abs(sway) * 0.9)
            .rotationEffect(.degrees(Double(-sway) * 3.2), anchor: UnitPoint(x: 0.5, y: 146.0 / 164.0))

            ZStack {
                Path { p in p.move(to: CGPoint(x: 26, y: 68)); p.addLine(to: CGPoint(x: 94, y: 68)) }
                    .stroke(pink, style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill).overlay(RoundedRectangle(cornerRadius: 1.6).stroke(pink, lineWidth: 1.6))
                    .frame(width: 5.8, height: 5.6).position(x: 40.1, y: 68.0)
                RoundedRectangle(cornerRadius: 1.6).fill(darkFill).overlay(RoundedRectangle(cornerRadius: 1.6).stroke(pink, lineWidth: 1.6))
                    .frame(width: 5.8, height: 5.6).position(x: 79.9, y: 68.0)
                Path { p in
                    p.move(to: CGPoint(x: 26, y: 68)); p.addLine(to: CGPoint(x: 22, y: 114)); p.addLine(to: CGPoint(x: 98, y: 114)); p.addLine(to: CGPoint(x: 94, y: 68))
                    p.move(to: CGPoint(x: 24, y: 91)); p.addLine(to: CGPoint(x: 96, y: 91))
                    p.move(to: CGPoint(x: 34, y: 68)); p.addLine(to: CGPoint(x: 32, y: 114))
                    p.move(to: CGPoint(x: 86, y: 68)); p.addLine(to: CGPoint(x: 88, y: 114))
                    p.move(to: CGPoint(x: 28, y: 114)); p.addLine(to: CGPoint(x: 36, y: 148)); p.addLine(to: CGPoint(x: 84, y: 148)); p.addLine(to: CGPoint(x: 92, y: 114))
                }
                .stroke(Color.white.opacity(0.40), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                ForEach([CGFloat(38.0), CGFloat(82.0)], id: \.self) { wx in
                    ZStack {
                        Circle().fill(darkFill).overlay(Circle().stroke(pink, lineWidth: 1.6)).frame(width: 9.2, height: 9.2)
                        Path { p in
                            p.move(to: CGPoint(x: 4.6, y: 0.8)); p.addLine(to: CGPoint(x: 4.6, y: 8.4))
                            p.move(to: CGPoint(x: 0.8, y: 4.6)); p.addLine(to: CGPoint(x: 8.4, y: 4.6))
                        }
                        .stroke(Color.white, lineWidth: 1.05)
                        .frame(width: 9.2, height: 9.2)
                    }
                    .rotationEffect(.degrees(wheelDeg))
                    .position(x: wx, y: 154)
                }
            }
            .offset(y: -abs(sway) * 0.6)
        }
    }


    private func solveClassroom2BoneIK(
        from a: CGPoint,
        to b: CGPoint,
        l1: CGFloat,
        l2: CGFloat,
        bendSign: CGFloat
    ) -> CGPoint {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let d = max(abs(l1 - l2) + 0.5, min(l1 + l2 - 0.1, hypot(dx, dy)))
        let base = atan2(dy, dx)
        let cosQ = max(-1.0, min(1.0, (l1 * l1 + d * d - l2 * l2) / (2.0 * l1 * d)))
        let theta = base + bendSign * acos(cosQ)
        return CGPoint(x: a.x + l1 * cos(theta), y: a.y + l1 * sin(theta))
    }


    private func classroomForegroundAudience(t: Double) -> some View {
        let fillCol = Color(red: 13.0 / 255.0, green: 12.0 / 255.0, blue: 21.0 / 255.0)
        let strokeCol = Color.white.opacity(0.26)
        let laughA = CGFloat(sin((t / 0.56) * .pi * 2.0))
        let laughB = CGFloat(sin(((t + 0.22) / 0.62) * .pi * 2.0))
        let laughC = CGFloat(sin(((t + 0.35) / 0.52) * .pi * 2.0))
        let laughD = CGFloat(sin(((t + 0.14) / 0.58) * .pi * 2.0))

        func flashVal(_ period: Double, _ offset: Double) -> Double {
            let p = ((t + offset).truncatingRemainder(dividingBy: period)) / period
            return (p > 0.12 && p < 0.34) ? sin(((p - 0.12) / 0.22) * .pi) : 0.0
        }
        let f1 = flashVal(1.7, 0.0)
        let f2 = flashVal(1.9, 0.6)
        let f3 = flashVal(1.5, 1.1)
        let f4 = flashVal(2.1, 0.3)

        func haPhase(_ period: Double, _ offset: Double) -> (CGFloat, Double) {
            let p = ((t + offset).truncatingRemainder(dividingBy: period)) / period
            let y = CGFloat(4.0 - p * 19.0)
            let op = p < 0.22 ? (p / 0.22) : max(0.0, 1.0 - (p - 0.22) / 0.78)
            return (y, op * 0.95)
        }
        let ha1 = haPhase(1.6, 0.0)
        let ha2 = haPhase(1.8, 0.8)
        let ha3 = haPhase(1.5, 0.45)

        return ZStack {
            Path { p in p.move(to: CGPoint(x: 0, y: 244)); p.addLine(to: CGPoint(x: 320, y: 244)) }
                .stroke(Color.white.opacity(0.18), lineWidth: 1.8)

            ZStack {
                Circle().fill(fillCol).overlay(Circle().stroke(strokeCol, lineWidth: 1.4))
                    .frame(width: 21, height: 21).position(x: 28, y: 216)
                let b1 = Path { p in
                    p.move(to: CGPoint(x: 10, y: 256))
                    p.addCurve(to: CGPoint(x: 28, y: 227), control1: CGPoint(x: 10, y: 232), control2: CGPoint(x: 19, y: 227))
                    p.addCurve(to: CGPoint(x: 46, y: 256), control1: CGPoint(x: 37, y: 227), control2: CGPoint(x: 46, y: 232))
                    p.closeSubpath()
                }
                b1.fill(fillCol); b1.stroke(strokeCol, lineWidth: 1.35)

                Circle().fill(fillCol).overlay(Circle().stroke(strokeCol, lineWidth: 1.4))
                    .frame(width: 21, height: 21).position(x: 68, y: 210)
                let b2 = Path { p in
                    p.move(to: CGPoint(x: 50, y: 254))
                    p.addCurve(to: CGPoint(x: 68, y: 222), control1: CGPoint(x: 50, y: 228), control2: CGPoint(x: 59, y: 222))
                    p.addCurve(to: CGPoint(x: 86, y: 254), control1: CGPoint(x: 77, y: 222), control2: CGPoint(x: 86, y: 228))
                    p.closeSubpath()
                }
                b2.fill(fillCol); b2.stroke(strokeCol, lineWidth: 1.35)
                Path { p in p.move(to: CGPoint(x: 78, y: 226)); p.addLine(to: CGPoint(x: 83, y: 206)) }
                    .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 38.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(pink, lineWidth: 1.2))
                    .frame(width: 9.5, height: 14).position(x: 83.75, y: 200)
            }
            .rotationEffect(.degrees(Double(laughA) * -2.6), anchor: UnitPoint(x: 64.0 / 320.0, y: 232.0 / 320.0))
            .offset(y: laughA * -2.2)

            ZStack {
                Circle().fill(fillCol).overlay(Circle().stroke(strokeCol, lineWidth: 1.4))
                    .frame(width: 22, height: 22).position(x: 106, y: 224)
                let b3 = Path { p in
                    p.move(to: CGPoint(x: 86, y: 262))
                    p.addCurve(to: CGPoint(x: 106, y: 235), control1: CGPoint(x: 86, y: 238), control2: CGPoint(x: 96, y: 235))
                    p.addCurve(to: CGPoint(x: 126, y: 262), control1: CGPoint(x: 116, y: 235), control2: CGPoint(x: 126, y: 238))
                    p.closeSubpath()
                }
                b3.fill(fillCol); b3.stroke(strokeCol, lineWidth: 1.35)
                Path { p in p.move(to: CGPoint(x: 114, y: 236)); p.addLine(to: CGPoint(x: 118, y: 218)) }
                    .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 38.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(pink, lineWidth: 1.2))
                    .frame(width: 9.5, height: 14).position(x: 117.75, y: 212)
            }
            .rotationEffect(.degrees(Double(laughC) * -2.4), anchor: UnitPoint(x: 110.0 / 320.0, y: 240.0 / 320.0))
            .offset(y: laughC * -2.2)

            ZStack {
                Circle().fill(fillCol).overlay(Circle().stroke(strokeCol, lineWidth: 1.4))
                    .frame(width: 22, height: 22).position(x: 214, y: 224)
                let b4 = Path { p in
                    p.move(to: CGPoint(x: 194, y: 262))
                    p.addCurve(to: CGPoint(x: 214, y: 235), control1: CGPoint(x: 194, y: 238), control2: CGPoint(x: 204, y: 235))
                    p.addCurve(to: CGPoint(x: 234, y: 262), control1: CGPoint(x: 224, y: 235), control2: CGPoint(x: 234, y: 238))
                    p.closeSubpath()
                }
                b4.fill(fillCol); b4.stroke(strokeCol, lineWidth: 1.35)
                Path { p in p.move(to: CGPoint(x: 206, y: 236)); p.addLine(to: CGPoint(x: 202, y: 218)) }
                    .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 38.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(pink, lineWidth: 1.2))
                    .frame(width: 9.5, height: 14).position(x: 202.25, y: 212)
            }
            .rotationEffect(.degrees(Double(laughD) * 2.4), anchor: UnitPoint(x: 210.0 / 320.0, y: 240.0 / 320.0))
            .offset(y: laughD * -2.2)

            ZStack {
                Circle().fill(fillCol).overlay(Circle().stroke(strokeCol, lineWidth: 1.4))
                    .frame(width: 21, height: 21).position(x: 252, y: 210)
                let b5 = Path { p in
                    p.move(to: CGPoint(x: 234, y: 254))
                    p.addCurve(to: CGPoint(x: 252, y: 222), control1: CGPoint(x: 234, y: 228), control2: CGPoint(x: 243, y: 222))
                    p.addCurve(to: CGPoint(x: 270, y: 254), control1: CGPoint(x: 261, y: 222), control2: CGPoint(x: 270, y: 228))
                    p.closeSubpath()
                }
                b5.fill(fillCol); b5.stroke(strokeCol, lineWidth: 1.35)
                Path { p in p.move(to: CGPoint(x: 242, y: 226)); p.addLine(to: CGPoint(x: 237, y: 206)) }
                    .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 38.0 / 255.0))
                    .overlay(RoundedRectangle(cornerRadius: 2).stroke(pink, lineWidth: 1.2))
                    .frame(width: 9.5, height: 14).position(x: 236.25, y: 200)

                Circle().fill(fillCol).overlay(Circle().stroke(strokeCol, lineWidth: 1.4))
                    .frame(width: 21, height: 21).position(x: 292, y: 216)
                let b6 = Path { p in
                    p.move(to: CGPoint(x: 274, y: 256))
                    p.addCurve(to: CGPoint(x: 292, y: 227), control1: CGPoint(x: 274, y: 232), control2: CGPoint(x: 283, y: 227))
                    p.addCurve(to: CGPoint(x: 310, y: 256), control1: CGPoint(x: 301, y: 227), control2: CGPoint(x: 310, y: 232))
                    p.closeSubpath()
                }
                b6.fill(fillCol); b6.stroke(strokeCol, lineWidth: 1.35)
            }
            .rotationEffect(.degrees(Double(laughB) * 2.6), anchor: UnitPoint(x: 256.0 / 320.0, y: 232.0 / 320.0))
            .offset(y: laughB * -2.2)

            Rectangle()
                .fill(Color(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 16.0 / 255.0))
                .frame(width: 320, height: 64)
                .position(x: 160, y: 288)
            Path { p in
                p.move(to: CGPoint(x: 0, y: 256)); p.addLine(to: CGPoint(x: 320, y: 256))
                p.move(to: CGPoint(x: 0, y: 296)); p.addLine(to: CGPoint(x: 320, y: 296))
            }
            .stroke(Color.white.opacity(0.15), lineWidth: 1.5)

            Text("HA!").font(.system(size: 9, weight: .heavy)).foregroundStyle(pink)
                .rotationEffect(.degrees(-8)).position(x: 28, y: 196 + ha1.0).opacity(ha1.1)
            Text("HAHA").font(.system(size: 8.5, weight: .heavy)).foregroundStyle(Color.white.opacity(0.82))
                .rotationEffect(.degrees(7)).position(x: 266, y: 192 + ha2.0).opacity(ha2.1)
            Text("LOL").font(.system(size: 8, weight: .heavy)).foregroundStyle(pink)
                .rotationEffect(.degrees(-5)).position(x: 98, y: 204 + ha3.0).opacity(ha3.1)

            ForEach(0..<4, id: \.self) { idx in
                let pts: [(CGFloat, CGFloat, Double, Color)] = [
                    (84, 199, f1, .white),
                    (236, 199, f2, pink),
                    (118, 212, f3, pink),
                    (202, 212, f4, .white)
                ]
                let item = pts[idx]
                Path { p in
                    p.move(to: CGPoint(x: item.0, y: item.1 - 7.5)); p.addLine(to: CGPoint(x: item.0, y: item.1 + 7.5))
                    p.move(to: CGPoint(x: item.0 - 7.5, y: item.1)); p.addLine(to: CGPoint(x: item.0 + 7.5, y: item.1))
                    p.move(to: CGPoint(x: item.0 - 5, y: item.1 - 5)); p.addLine(to: CGPoint(x: item.0 + 5, y: item.1 + 5))
                    p.move(to: CGPoint(x: item.0 + 5, y: item.1 - 5)); p.addLine(to: CGPoint(x: item.0 - 5, y: item.1 + 5))
                }
                .stroke(item.3, style: StrokeStyle(lineWidth: 1.45, lineCap: .round))
                .scaleEffect(0.55 + CGFloat(item.2) * 0.70, anchor: UnitPoint(x: item.0 / 320.0, y: item.1 / 320.0))
                .opacity(item.2)
            }
        }
        .frame(width: 320, height: 320)
    }

    private var classroomStaticBackdrop: some View {
        ZStack {
            Color(red: 11.0 / 255.0, green: 10.0 / 255.0, blue: 18.0 / 255.0)
            Path { p in
                p.move(to: CGPoint(x: 116, y: 60)); p.addLine(to: CGPoint(x: 204, y: 60))
                p.addLine(to: CGPoint(x: 248, y: 204)); p.addLine(to: CGPoint(x: 72, y: 204))
                p.closeSubpath()
            }
            .fill(pink.opacity(0.065))
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.white.opacity(0.22))
                .frame(width: 104, height: 4)
                .position(x: 160, y: 64)

            Path { p in p.move(to: CGPoint(x: 0, y: 194)); p.addLine(to: CGPoint(x: 320, y: 194)) }
                .stroke(Color.white.opacity(0.20), lineWidth: 1.4)
            Path { p in
                p.move(to: CGPoint(x: 46, y: 64)); p.addLine(to: CGPoint(x: 46, y: 194)); p.addLine(to: CGPoint(x: 0, y: 240))
                p.move(to: CGPoint(x: 274, y: 64)); p.addLine(to: CGPoint(x: 274, y: 194)); p.addLine(to: CGPoint(x: 320, y: 240))
            }
            .stroke(Color.white.opacity(0.12), lineWidth: 1.2)

            let winL = Path { p in
                p.move(to: CGPoint(x: 8, y: 80)); p.addLine(to: CGPoint(x: 38, y: 86))
                p.addLine(to: CGPoint(x: 38, y: 164)); p.addLine(to: CGPoint(x: 8, y: 172))
                p.closeSubpath()
            }
            winL.fill(Color(red: 18.0 / 255.0, green: 19.0 / 255.0, blue: 32.0 / 255.0))
            winL.stroke(Color.white.opacity(0.22), lineWidth: 1.3)
            Path { p in
                p.move(to: CGPoint(x: 23, y: 83)); p.addLine(to: CGPoint(x: 23, y: 168))
                p.move(to: CGPoint(x: 8, y: 125)); p.addLine(to: CGPoint(x: 38, y: 125))
            }
            .stroke(Color.white.opacity(0.14), lineWidth: 1.1)

            Circle()
                .fill(Color(red: 18.0 / 255.0, green: 19.0 / 255.0, blue: 32.0 / 255.0))
                .overlay(Circle().stroke(Color.white.opacity(0.28), lineWidth: 1.4))
                .frame(width: 21, height: 21)
                .position(x: 294, y: 94)
            Path { p in
                p.move(to: CGPoint(x: 294, y: 94)); p.addLine(to: CGPoint(x: 294, y: 87.5))
                p.move(to: CGPoint(x: 294, y: 94)); p.addLine(to: CGPoint(x: 299, y: 96.5))
            }
            .stroke(pink, style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            let poster = Path { p in
                p.move(to: CGPoint(x: 282, y: 116)); p.addLine(to: CGPoint(x: 312, y: 112))
                p.addLine(to: CGPoint(x: 312, y: 168)); p.addLine(to: CGPoint(x: 282, y: 164))
                p.closeSubpath()
            }
            poster.fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 30.0 / 255.0))
            poster.stroke(Color.white.opacity(0.20), lineWidth: 1.2)
            Path { p in
                p.move(to: CGPoint(x: 287, y: 126)); p.addLine(to: CGPoint(x: 307, y: 124))
                p.move(to: CGPoint(x: 287, y: 136)); p.addLine(to: CGPoint(x: 303, y: 135))
                p.move(to: CGPoint(x: 287, y: 146)); p.addLine(to: CGPoint(x: 306, y: 145))
            }
            .stroke(Color.white.opacity(0.14), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

            RoundedRectangle(cornerRadius: 3.5)
                .fill(Color(red: 19.0 / 255.0, green: 21.0 / 255.0, blue: 32.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 3.5).stroke(Color.white.opacity(0.26), lineWidth: 1.7))
                .frame(width: 212, height: 82)
                .position(x: 160, y: 113)
            RoundedRectangle(cornerRadius: 2)
                .fill(Color(red: 13.0 / 255.0, green: 16.0 / 255.0, blue: 24.0 / 255.0))
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(Color.white.opacity(0.09), lineWidth: 1))
                .frame(width: 202, height: 72)
                .position(x: 160, y: 113)
            Text("NAKED PUNISHMENT")
                .font(.system(size: 11.2, weight: .heavy))
                .tracking(1.3)
                .foregroundStyle(Color.white.opacity(0.86))
                .position(x: 160, y: 90.5)
            Path { p in
                p.move(to: CGPoint(x: 90, y: 99.5)); p.addLine(to: CGPoint(x: 230, y: 99.5))
            }
            .stroke(pink.opacity(0.78), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
            Path { p in
                p.move(to: CGPoint(x: 70, y: 112)); p.addLine(to: CGPoint(x: 104, y: 112))
                p.move(to: CGPoint(x: 70, y: 122)); p.addLine(to: CGPoint(x: 96, y: 122))
                p.move(to: CGPoint(x: 214, y: 112)); p.addLine(to: CGPoint(x: 248, y: 112))
                p.move(to: CGPoint(x: 220, y: 122)); p.addLine(to: CGPoint(x: 246, y: 122))
            }
            .stroke(Color.white.opacity(0.15), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))
            Path { p in p.move(to: CGPoint(x: 50, y: 155)); p.addLine(to: CGPoint(x: 270, y: 155)) }
                .stroke(Color.white.opacity(0.32), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
            RoundedRectangle(cornerRadius: 1)
                .fill(pink.opacity(0.75))
                .frame(width: 15, height: 3.5)
                .position(x: 221.5, y: 152.75)
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.white.opacity(0.48))
                .frame(width: 10, height: 3)
                .position(x: 239, y: 153)

            let podium = Path { p in
                p.move(to: CGPoint(x: 52, y: 158)); p.addLine(to: CGPoint(x: 82, y: 162))
                p.addLine(to: CGPoint(x: 79, y: 198)); p.addLine(to: CGPoint(x: 49, y: 198))
                p.closeSubpath()
            }
            podium.fill(Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 26.0 / 255.0))
            podium.stroke(Color.white.opacity(0.25), style: StrokeStyle(lineWidth: 1.4, lineJoin: .round))
            Path { p in p.move(to: CGPoint(x: 48, y: 157)); p.addLine(to: CGPoint(x: 86, y: 161.5)) }
                .stroke(pink.opacity(0.80), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

            Path { p in
                p.move(to: CGPoint(x: 104, y: 194)); p.addLine(to: CGPoint(x: 72, y: 252))
                p.move(to: CGPoint(x: 216, y: 194)); p.addLine(to: CGPoint(x: 248, y: 252))
            }
            .stroke(Color.white.opacity(0.08), lineWidth: 1.1)
        }
        .frame(width: 320, height: 320)
    }

    private func classroomCapsulePath(
        from p1: CGPoint, r1: CGFloat,
        to p2: CGPoint, r2: CGFloat,
        bulge: CGFloat = 0.0
    ) -> Path {
        let dx = p2.x - p1.x
        let dy = p2.y - p1.y
        let len = max(0.001, hypot(dx, dy))
        let rx = -dy / len
        let ry = dx / len
        let mx = (p1.x + p2.x) * 0.5
        let my = (p1.y + p2.y) * 0.5
        let rm = (r1 + r2) * 0.5 + bulge

        let a1 = CGPoint(x: p1.x + rx * r1, y: p1.y + ry * r1)
        let a2 = CGPoint(x: p2.x + rx * r2, y: p2.y + ry * r2)
        let am = CGPoint(x: mx + rx * rm, y: my + ry * rm)
        let b1 = CGPoint(x: p1.x - rx * r1, y: p1.y - ry * r1)
        let b2 = CGPoint(x: p2.x - rx * r2, y: p2.y - ry * r2)
        let bm = CGPoint(x: mx - rx * rm, y: my - ry * rm)

        return Path { p in
            p.move(to: a1)
            p.addQuadCurve(to: a2, control: am)
            p.addLine(to: b2)
            p.addQuadCurve(to: b1, control: bm)
            p.closeSubpath()
            p.addEllipse(in: CGRect(x: p1.x - r1, y: p1.y - r1, width: r1 * 2, height: r1 * 2))
            p.addEllipse(in: CGRect(x: p2.x - r2, y: p2.y - r2, width: r2 * 2, height: r2 * 2))
        }
    }

    private func classroomAnkleSquatsScene(t: Double) -> some View {
        let p = (t / 5.4).truncatingRemainder(dividingBy: 1.0)
        func smoother(_ x: Double) -> CGFloat {
            let c = max(0.0, min(1.0, x))
            return CGFloat(c * c * c * (c * (c * 6.0 - 15.0) + 10.0))
        }

        let wL: CGFloat
        let wR: CGFloat
        let liftL: CGFloat
        let liftR: CGFloat
        if p < 0.10 {
            wL = 0.0; wR = 0.0; liftL = 0.0; liftR = 0.0
        } else if p < 0.24 {
            let uL = max(0.0, min(1.0, (p - 0.10) / 0.09))
            let uR = max(0.0, min(1.0, (p - 0.14) / 0.09))
            wL = smoother(uL); wR = smoother(uR)
            liftL = CGFloat(sin(uL * .pi)) * 3.0
            liftR = CGFloat(sin(uR * .pi)) * 3.0
        } else if p < 0.93 {
            wL = 1.0; wR = 1.0; liftL = 0.0; liftR = 0.0
        } else {
            let uB = (p - 0.93) / 0.07
            let b = 1.0 - smoother(uB)
            wL = b; wR = b
            liftL = CGFloat(sin(uB * .pi)) * 2.2
            liftR = liftL
        }

        let swayX = (wR - wL) * 2.4

        let fold: CGFloat
        if p < 0.24 {
            fold = 0.0
        } else if p < 0.38 {
            fold = smoother((p - 0.24) / 0.14)
        } else if p < 0.86 {
            fold = 1.0
        } else if p < 0.93 {
            fold = 1.0 - smoother((p - 0.86) / 0.07)
        } else {
            fold = 0.0
        }

        let depth: CGFloat
        let jiggle: CGFloat
        let hairSway: Double
        let hairTipLag: Double
        let hairStretch: CGFloat
        let hairBob: CGFloat

        if p >= 0.38 && p <= 0.86 {
            let uTot = (p - 0.38) / 0.48
            let repIdx = uTot * 4.0
            let r = repIdx.truncatingRemainder(dividingBy: 1.0)
            let dRaw: Double
            if r < 0.45 {
                dRaw = pow(max(0.0, 0.5 - 0.5 * cos((r / 0.45) * .pi)), 1.15)
            } else {
                dRaw = pow(max(0.0, 0.5 + 0.5 * cos(((r - 0.45) / 0.55) * .pi)), 0.90)
            }
            let env = smoother(min(1.0, min(uTot / 0.05, (1.0 - uTot) / 0.05)))
            depth = CGFloat(dRaw) * env
            jiggle = CGFloat(sin((repIdx - 0.13) * 2.0 * .pi)) * env
            hairSway = (sin((repIdx * 0.5 - 0.06) * 2.0 * .pi) * 16.0
                        + sin((repIdx - 0.14) * 2.0 * .pi) * 5.0) * Double(env)
            hairTipLag = (sin((repIdx * 0.5 - 0.22) * 2.0 * .pi) * 13.0
                          + sin((repIdx - 0.30) * 2.0 * .pi) * 5.5) * Double(env)
            hairStretch = 1.0 + 0.12 * CGFloat(sin((repIdx - 0.18) * 2.0 * .pi)) * env
            hairBob = 2.8 * CGFloat(sin((repIdx - 0.14) * 2.0 * .pi)) * env
        } else {
            depth = 0.05 * CGFloat(sin(Double(fold) * .pi))
            jiggle = 0.0
            hairSway = sin(p * 8.0 * .pi) * 3.0 * Double(fold)
            hairTipLag = sin((p - 0.03) * 8.0 * .pi) * 2.5 * Double(fold)
            hairStretch = 1.0
            hairBob = 0.0
        }

        let breathY = CGFloat(sin(p * 12.0 * .pi)) * 0.55 * (1.0 - fold)
        let ankL = CGPoint(x: 51.0 + (35.5 - 51.0) * wL, y: 146.5 - liftL)
        let ankR = CGPoint(x: 69.0 + (84.5 - 69.0) * wR, y: 146.5 - liftR)
        let widenDrop = 3.2 * ((wL + wR) * 0.5)
        let dy = widenDrop + depth * 23.5 + breathY

        let hipL = CGPoint(x: 48.0 + swayX, y: 81.8 + dy)
        let hipR = CGPoint(x: 72.0 + swayX, y: 81.8 + dy)
        let kneeL = solveClassroom2BoneIK(from: ankL, to: hipL, l1: 32.5, l2: 32.5, bendSign: -1.0)
        let kneeR = solveClassroom2BoneIK(from: ankR, to: hipR, l1: 32.5, l2: 32.5, bendSign: 1.0)

        let shL = CGPoint(x: 43.5 + swayX + (39.0 - 43.5) * fold, y: 45.0 + (82.0 - 45.0) * fold + dy)
        let shR = CGPoint(x: 76.5 + swayX + (81.0 - 76.5) * fold, y: 45.0 + (82.0 - 45.0) * fold + dy)
        let handL = CGPoint(x: 39.5 + swayX + (ankL.x - 1.2 - (39.5 + swayX)) * fold, y: 102.0 + (ankL.y - 1.0 - 102.0) * fold)
        let handR = CGPoint(x: 80.5 + swayX + (ankR.x + 1.2 - (80.5 + swayX)) * fold, y: 102.0 + (ankR.y - 1.0 - 102.0) * fold)
        let armLenL = max(16.0, min(31.5, hypot(handL.x - shL.x, handL.y - shL.y) * 0.53))
        let armLenR = max(16.0, min(31.5, hypot(handR.x - shR.x, handR.y - shR.y) * 0.53))
        let elbL = solveClassroom2BoneIK(from: shL, to: handL, l1: armLenL, l2: armLenL, bendSign: 1.0)
        let elbR = solveClassroom2BoneIK(from: shR, to: handR, l1: armLenR, l2: armLenR, bendSign: -1.0)

        let gripOp = Double(smoother((Double(fold) - 0.72) / 0.24))
        let upperBackSY = max(0.06, 1.0 - 0.90 * fold)
        let upperBackOp = fold <= 0.52 ? 1.0 : max(0.0, 1.0 - Double(fold - 0.52) / 0.36)
        let hangHairOp = Double(smoother((Double(fold) - 0.48) / 0.42))

        let cheekSX = 1.0 + 0.065 * depth + 0.032 * jiggle
        let cheekSY = 1.0 - 0.075 * depth - 0.038 * jiggle
        let cheekDX = -1.4 * depth - 0.6 * jiggle
        let cheekDY = 1.6 * depth + 1.2 * jiggle
        let cheekRot = Double(2.4 * depth + 1.4 * jiggle)
        let arcOp = fold < 0.85 ? 0.0 : min(0.95, 0.14 + 0.80 * Double(abs(jiggle)))
        let spreadRatio = (ankR.x - ankL.x) / 49.0

        let sw: CGFloat = 2.2
        let asw: CGFloat = 1.95

        return ZStack {
            classroomStaticBackdrop
                .drawingGroup()

            ZStack {
                Ellipse()
                    .fill(Color.black.opacity(0.40 + Double(depth) * 0.20))
                    .frame(width: 68 * (0.55 + 0.55 * spreadRatio + 0.22 * depth), height: 9.6)
                    .position(x: 60 + swayX, y: 154)

                ZStack {
                    // LAYER 1 (BEHIND LEGS): 2-Pass Seamless Arms (never visible through legs!)
                    classroomCapsulePath(from: shL, r1: 2.9 + asw, to: elbL, r2: 2.4 + asw, bulge: 0.25).fill(Color.white)
                    classroomCapsulePath(from: elbL, r1: 2.4 + asw, to: handL, r2: 2.0 + asw, bulge: 0.20).fill(Color.white)
                    classroomCapsulePath(from: shL, r1: 2.9, to: elbL, r2: 2.4, bulge: 0.25).fill(darkFill)
                    classroomCapsulePath(from: elbL, r1: 2.4, to: handL, r2: 2.0, bulge: 0.20).fill(darkFill)

                    classroomCapsulePath(from: shR, r1: 2.9 + asw, to: elbR, r2: 2.4 + asw, bulge: 0.25).fill(Color.white)
                    classroomCapsulePath(from: elbR, r1: 2.4 + asw, to: handR, r2: 2.0 + asw, bulge: 0.20).fill(Color.white)
                    classroomCapsulePath(from: shR, r1: 2.9, to: elbR, r2: 2.4, bulge: 0.25).fill(darkFill)
                    classroomCapsulePath(from: elbR, r1: 2.4, to: handR, r2: 2.0, bulge: 0.20).fill(darkFill)

                    // LAYER 2: Swaying Layered Pendulum Hair between her legs
                    ZStack {
                        let crown = Path { p in
                            p.move(to: CGPoint(x: 51.0, y: 88))
                            p.addCurve(to: CGPoint(x: 60.0, y: 109), control1: CGPoint(x: 49.5, y: 98), control2: CGPoint(x: 52.0, y: 107))
                            p.addCurve(to: CGPoint(x: 69.0, y: 88), control1: CGPoint(x: 68.0, y: 107), control2: CGPoint(x: 70.5, y: 98))
                            p.closeSubpath()
                        }
                        crown.fill(darkFill)
                        crown.stroke(Color.white.opacity(0.78), style: StrokeStyle(lineWidth: 1.75, lineCap: .round))
                        Ellipse().fill(pink.opacity(0.85)).frame(width: 8.4, height: 3.2).position(x: 60, y: 107.2)

                        ZStack {
                            let lockL = Path { p in
                                p.move(to: CGPoint(x: 54.2, y: 106))
                                p.addCurve(to: CGPoint(x: 53.8, y: 129), control1: CGPoint(x: 51.2, y: 114), control2: CGPoint(x: 50.8, y: 122))
                                p.addCurve(to: CGPoint(x: 58.0, y: 107), control1: CGPoint(x: 56.2, y: 125), control2: CGPoint(x: 57.5, y: 117))
                                p.closeSubpath()
                            }
                            lockL.fill(darkFill)
                            lockL.stroke(Color.white.opacity(0.76), style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))

                            let lockR = Path { p in
                                p.move(to: CGPoint(x: 65.8, y: 106))
                                p.addCurve(to: CGPoint(x: 66.2, y: 129), control1: CGPoint(x: 68.8, y: 114), control2: CGPoint(x: 69.2, y: 122))
                                p.addCurve(to: CGPoint(x: 62.0, y: 107), control1: CGPoint(x: 63.8, y: 125), control2: CGPoint(x: 62.5, y: 117))
                                p.closeSubpath()
                            }
                            lockR.fill(darkFill)
                            lockR.stroke(Color.white.opacity(0.76), style: StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))

                            let lockC = Path { p in
                                p.move(to: CGPoint(x: 57.6, y: 106))
                                p.addCurve(to: CGPoint(x: 60.0, y: 133), control1: CGPoint(x: 56.2, y: 115), control2: CGPoint(x: 57.0, y: 125))
                                p.addCurve(to: CGPoint(x: 62.4, y: 106), control1: CGPoint(x: 63.0, y: 125), control2: CGPoint(x: 63.8, y: 115))
                                p.closeSubpath()
                            }
                            lockC.fill(darkFill)
                            lockC.stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.55, lineCap: .round, lineJoin: .round))
                        }
                        .rotationEffect(.degrees(hairTipLag), anchor: UnitPoint(x: 0.5, y: 106.0 / 164.0))
                    }
                    .scaleEffect(x: 1.0, y: hairStretch, anchor: UnitPoint(x: 0.5, y: 90.0 / 164.0))
                    .rotationEffect(.degrees(hairSway), anchor: UnitPoint(x: 0.5, y: 90.0 / 164.0))
                    .offset(x: swayX, y: dy + hairBob)
                    .opacity(hangHairOp)

                    // LAYER 3 (2-PASS SILHOUETTE MASKED LEGS + PELVIS)
                    classroomCapsulePath(from: ankL, r1: 3.2 + sw, to: kneeL, r2: 5.4 + sw, bulge: 1.1).fill(Color.white)
                    classroomCapsulePath(from: kneeL, r1: 5.4 + sw, to: hipL, r2: 9.0 + sw, bulge: 1.3).fill(Color.white)
                    classroomCapsulePath(from: ankR, r1: 3.2 + sw, to: kneeR, r2: 5.4 + sw, bulge: 1.1).fill(Color.white)
                    classroomCapsulePath(from: kneeR, r1: 5.4 + sw, to: hipR, r2: 9.0 + sw, bulge: 1.3).fill(Color.white)
                    Path { p in
                        p.move(to: CGPoint(x: 46.2, y: 68.0))
                        p.addCurve(to: CGPoint(x: 30.0, y: 88.2), control1: CGPoint(x: 37.6, y: 71.2), control2: CGPoint(x: 30.2, y: 78.4))
                        p.addCurve(to: CGPoint(x: 60.0, y: 99.6), control1: CGPoint(x: 29.8, y: 99.8), control2: CGPoint(x: 42.6, y: 106.2))
                        p.addCurve(to: CGPoint(x: 90.0, y: 88.2), control1: CGPoint(x: 77.4, y: 106.2), control2: CGPoint(x: 90.2, y: 99.8))
                        p.addCurve(to: CGPoint(x: 73.8, y: 68.0), control1: CGPoint(x: 89.8, y: 78.4), control2: CGPoint(x: 82.4, y: 71.2))
                        p.closeSubpath()
                    }
                    .fill(Color.white)
                    .offset(x: swayX, y: dy)

                    classroomCapsulePath(from: ankL, r1: 3.2, to: kneeL, r2: 5.4, bulge: 1.1).fill(darkFill)
                    classroomCapsulePath(from: kneeL, r1: 5.4, to: hipL, r2: 9.0, bulge: 1.3).fill(darkFill)
                    classroomCapsulePath(from: ankR, r1: 3.2, to: kneeR, r2: 5.4, bulge: 1.1).fill(darkFill)
                    classroomCapsulePath(from: kneeR, r1: 5.4, to: hipR, r2: 9.0, bulge: 1.3).fill(darkFill)
                    Path { p in
                        p.move(to: CGPoint(x: 47.8, y: 70.0))
                        p.addCurve(to: CGPoint(x: 32.0, y: 88.2), control1: CGPoint(x: 39.4, y: 73.0), control2: CGPoint(x: 32.2, y: 79.6))
                        p.addCurve(to: CGPoint(x: 60.0, y: 98.0), control1: CGPoint(x: 31.8, y: 98.4), control2: CGPoint(x: 43.6, y: 104.2))
                        p.addCurve(to: CGPoint(x: 88.0, y: 88.2), control1: CGPoint(x: 76.4, y: 104.2), control2: CGPoint(x: 88.2, y: 98.4))
                        p.addCurve(to: CGPoint(x: 72.2, y: 70.0), control1: CGPoint(x: 87.8, y: 79.6), control2: CGPoint(x: 80.6, y: 73.0))
                        p.closeSubpath()
                    }
                    .fill(darkFill)
                    .offset(x: swayX, y: dy)

                    // LAYER 4: Planted Sneakers + Outer Ankle Gripping Fingers
                    let dAnkLx = ankL.x - 51.0, dAnkLy = ankL.y - 146.5
                    let dAnkRx = ankR.x - 69.0, dAnkRy = ankR.y - 146.5
                    ZStack {
                        let shoeL = Path { p in
                            p.move(to: CGPoint(x: 46.4, y: 146.5)); p.addLine(to: CGPoint(x: 55.6, y: 146.5))
                            p.addLine(to: CGPoint(x: 55.2, y: 152.8)); p.addQuadCurve(to: CGPoint(x: 45.8, y: 152.6), control: CGPoint(x: 50.8, y: 154.8))
                            p.closeSubpath()
                        }
                        shoeL.fill(darkFill); shoeL.stroke(Color.white, style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                        Path { p in p.move(to: CGPoint(x: 47.2, y: 150.8)); p.addLine(to: CGPoint(x: 54.6, y: 150.8)) }
                            .stroke(pink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        let gripL = Path { p in
                            p.move(to: CGPoint(x: 46.4, y: 143.6))
                            p.addCurve(to: CGPoint(x: 53.2, y: 145.6), control1: CGPoint(x: 45.8, y: 147.8), control2: CGPoint(x: 52.0, y: 148.6))
                            p.addCurve(to: CGPoint(x: 46.4, y: 143.6), control1: CGPoint(x: 53.4, y: 144.0), control2: CGPoint(x: 51.4, y: 142.8))
                            p.closeSubpath()
                        }
                        gripL.fill(darkFill).opacity(gripOp)
                        gripL.stroke(Color.white, lineWidth: 1.55).opacity(gripOp)
                    }
                    .offset(x: dAnkLx, y: dAnkLy)

                    ZStack {
                        let shoeR = Path { p in
                            p.move(to: CGPoint(x: 64.4, y: 146.5)); p.addLine(to: CGPoint(x: 73.6, y: 146.5))
                            p.addLine(to: CGPoint(x: 74.2, y: 152.6)); p.addQuadCurve(to: CGPoint(x: 64.8, y: 152.8), control: CGPoint(x: 69.2, y: 154.8))
                            p.closeSubpath()
                        }
                        shoeR.fill(darkFill); shoeR.stroke(Color.white, style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                        Path { p in p.move(to: CGPoint(x: 65.4, y: 150.8)); p.addLine(to: CGPoint(x: 72.8, y: 150.8)) }
                            .stroke(pink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                        let gripR = Path { p in
                            p.move(to: CGPoint(x: 73.6, y: 143.6))
                            p.addCurve(to: CGPoint(x: 66.8, y: 145.6), control1: CGPoint(x: 74.2, y: 147.8), control2: CGPoint(x: 68.0, y: 148.6))
                            p.addCurve(to: CGPoint(x: 73.6, y: 143.6), control1: CGPoint(x: 66.6, y: 144.0), control2: CGPoint(x: 68.6, y: 142.8))
                            p.closeSubpath()
                        }
                        gripR.fill(darkFill).opacity(gripOp)
                        gripR.stroke(Color.white, lineWidth: 1.55).opacity(gripOp)
                    }
                    .offset(x: dAnkRx, y: dAnkRy)

                    // LAYER 5: Upright-to-Fold Back/Head + Bare Rounded Glute Cheeks + Cleft + Pink Bounce Arcs
                    ZStack {
                        ZStack {
                            let backShape = Path { p in
                                p.move(to: CGPoint(x: 56.2, y: 31.0))
                                p.addCurve(to: CGPoint(x: 42.6, y: 42.6), control1: CGPoint(x: 55.2, y: 36.2), control2: CGPoint(x: 49.6, y: 39.2))
                                p.addCurve(to: CGPoint(x: 45.2, y: 52.0), control1: CGPoint(x: 41.0, y: 46.0), control2: CGPoint(x: 42.0, y: 50.2))
                                p.addCurve(to: CGPoint(x: 48.2, y: 74.0), control1: CGPoint(x: 47.2, y: 59.0), control2: CGPoint(x: 48.6, y: 66.2))
                                p.addLine(to: CGPoint(x: 71.8, y: 74.0))
                                p.addCurve(to: CGPoint(x: 74.8, y: 52.0), control1: CGPoint(x: 71.4, y: 66.2), control2: CGPoint(x: 72.8, y: 59.0))
                                p.addCurve(to: CGPoint(x: 77.4, y: 42.6), control1: CGPoint(x: 78.0, y: 50.2), control2: CGPoint(x: 79.0, y: 46.0))
                                p.addCurve(to: CGPoint(x: 63.8, y: 31.0), control1: CGPoint(x: 70.4, y: 39.2), control2: CGPoint(x: 64.8, y: 36.2))
                                p.closeSubpath()
                            }
                            backShape.fill(darkFill)
                            backShape.stroke(Color.white, style: StrokeStyle(lineWidth: 2.1, lineCap: .round, lineJoin: .round))
                            Path { p in p.move(to: CGPoint(x: 60, y: 39.0)); p.addLine(to: CGPoint(x: 60, y: 72.0)) }
                                .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                            let topBand = Path { p in
                                p.move(to: CGPoint(x: 46.2, y: 52.4)); p.addQuadCurve(to: CGPoint(x: 73.8, y: 52.4), control: CGPoint(x: 60, y: 55.6))
                                p.addLine(to: CGPoint(x: 72.8, y: 57.8)); p.addQuadCurve(to: CGPoint(x: 47.2, y: 57.8), control: CGPoint(x: 60, y: 60.6))
                                p.closeSubpath()
                            }
                            topBand.fill(pink.opacity(0.30)); topBand.stroke(pink, style: StrokeStyle(lineWidth: 1.7, lineJoin: .round))
                            Path { p in
                                p.move(to: CGPoint(x: 50.5, y: 40.4)); p.addLine(to: CGPoint(x: 49.5, y: 52.8))
                                p.move(to: CGPoint(x: 69.5, y: 40.4)); p.addLine(to: CGPoint(x: 70.5, y: 52.8))
                            }.stroke(pink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                            let head = Path { p in
                                p.move(to: CGPoint(x: 52.8, y: 23.0))
                                p.addCurve(to: CGPoint(x: 67.2, y: 23.0), control1: CGPoint(x: 52.6, y: 15.2), control2: CGPoint(x: 67.4, y: 15.2))
                                p.addCurve(to: CGPoint(x: 60.0, y: 32.8), control1: CGPoint(x: 67.2, y: 29.0), control2: CGPoint(x: 64.0, y: 32.8))
                                p.addCurve(to: CGPoint(x: 52.8, y: 23.0), control1: CGPoint(x: 56.0, y: 32.8), control2: CGPoint(x: 52.8, y: 29.0))
                                p.closeSubpath()
                            }
                            head.fill(darkFill); head.stroke(Color.white, style: StrokeStyle(lineWidth: 2.0, lineCap: .round))
                            let pony = Path { p in
                                p.move(to: CGPoint(x: 56.2, y: 29.5))
                                p.addCurve(to: CGPoint(x: 57.8, y: 48.6), control1: CGPoint(x: 54.4, y: 36.4), control2: CGPoint(x: 54.8, y: 43.4))
                                p.addCurve(to: CGPoint(x: 63.4, y: 43.0), control1: CGPoint(x: 60.0, y: 50.6), control2: CGPoint(x: 62.2, y: 48.6))
                                p.addCurve(to: CGPoint(x: 62.6, y: 29.5), control1: CGPoint(x: 64.2, y: 37.4), control2: CGPoint(x: 63.8, y: 32.2))
                            }
                            pony.fill(darkFill); pony.stroke(Color.white, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                            Ellipse().fill(pink).frame(width: 7.8, height: 3.2).position(x: 60, y: 29.2)
                        }
                        .scaleEffect(x: 1.0, y: upperBackSY, anchor: UnitPoint(x: 0.5, y: 76.0 / 164.0))
                        .opacity(upperBackOp)

                        Circle().fill(Color(white: 0.9)).frame(width: 2.0, height: 2.0).position(x: 54.8, y: 73.4)
                        Circle().fill(Color(white: 0.9)).frame(width: 2.0, height: 2.0).position(x: 65.2, y: 73.4)

                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 59.4, y: 74.6))
                                p.addCurve(to: CGPoint(x: 32.2, y: 89.2), control1: CGPoint(x: 46.4, y: 73.8), control2: CGPoint(x: 33.4, y: 79.6))
                                p.addCurve(to: CGPoint(x: 59.4, y: 96.4), control1: CGPoint(x: 31.0, y: 99.6), control2: CGPoint(x: 44.4, y: 105.6))
                                p.closeSubpath()
                            }.fill(darkFill.opacity(0.97))
                            Path { p in
                                p.move(to: CGPoint(x: 32.4, y: 86.2))
                                p.addCurve(to: CGPoint(x: 59.4, y: 96.2), control1: CGPoint(x: 30.8, y: 99.6), control2: CGPoint(x: 44.6, y: 105.8))
                            }.stroke(Color.white, style: StrokeStyle(lineWidth: 2.45, lineCap: .round))
                            Path { p in
                                p.move(to: CGPoint(x: 38.2, y: 82.8)); p.addQuadCurve(to: CGPoint(x: 54.0, y: 81.2), control: CGPoint(x: 46.0, y: 78.8))
                            }.stroke(Color.white.opacity(0.38), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                        }
                        .scaleEffect(x: cheekSX, y: cheekSY, anchor: UnitPoint(x: 48.0 / 120.0, y: 86.0 / 164.0))
                        .rotationEffect(.degrees(cheekRot), anchor: UnitPoint(x: 48.0 / 120.0, y: 86.0 / 164.0))
                        .offset(x: cheekDX, y: cheekDY)

                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 60.6, y: 74.6))
                                p.addCurve(to: CGPoint(x: 87.8, y: 89.2), control1: CGPoint(x: 73.6, y: 73.8), control2: CGPoint(x: 86.6, y: 79.6))
                                p.addCurve(to: CGPoint(x: 60.6, y: 96.4), control1: CGPoint(x: 89.0, y: 99.6), control2: CGPoint(x: 75.6, y: 105.6))
                                p.closeSubpath()
                            }.fill(darkFill.opacity(0.97))
                            Path { p in
                                p.move(to: CGPoint(x: 87.6, y: 86.2))
                                p.addCurve(to: CGPoint(x: 60.6, y: 96.2), control1: CGPoint(x: 89.2, y: 99.6), control2: CGPoint(x: 75.4, y: 105.8))
                            }.stroke(Color.white, style: StrokeStyle(lineWidth: 2.45, lineCap: .round))
                            Path { p in
                                p.move(to: CGPoint(x: 81.8, y: 82.8)); p.addQuadCurve(to: CGPoint(x: 66.0, y: 81.2), control: CGPoint(x: 74.0, y: 78.8))
                            }.stroke(Color.white.opacity(0.38), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                        }
                        .scaleEffect(x: cheekSX, y: cheekSY, anchor: UnitPoint(x: 72.0 / 120.0, y: 86.0 / 164.0))
                        .rotationEffect(.degrees(-cheekRot), anchor: UnitPoint(x: 72.0 / 120.0, y: 86.0 / 164.0))
                        .offset(x: -cheekDX, y: cheekDY)

                        Path { p in p.move(to: CGPoint(x: 60, y: 75.0)); p.addLine(to: CGPoint(x: 60, y: 97.2)) }
                            .stroke(Color(white: 0.95), style: StrokeStyle(lineWidth: 1.9, lineCap: .round))

                        Path { p in
                            p.move(to: CGPoint(x: 26.6, y: 81.0)); p.addQuadCurve(to: CGPoint(x: 26.6, y: 97.0), control: CGPoint(x: 21.6, y: 89.0))
                            p.move(to: CGPoint(x: 93.4, y: 81.0)); p.addQuadCurve(to: CGPoint(x: 93.4, y: 97.0), control: CGPoint(x: 98.4, y: 89.0))
                        }
                        .stroke(pink, style: StrokeStyle(lineWidth: 1.65, lineCap: .round))
                        .scaleEffect(0.96 + abs(jiggle) * 0.12, anchor: UnitPoint(x: 0.5, y: 86.0 / 164.0))
                        .opacity(arcOp)
                    }
                    .offset(x: swayX, y: dy)
                }
                .compositingGroup()
                .opacity(0.68)
            }
            .frame(width: 120, height: 164)
            .scaleEffect(0.60)
            .position(x: 160, y: 157.2)

            classroomForegroundAudience(t: t)
        }
        .frame(width: 320, height: 320)
        .clipped()
    }
}



private struct VFThrottledAnimationTimeline<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var isVisible = false
    let fps: Double
    let content: (Date) -> Content

    init(fps: Double = 30.0, @ViewBuilder content: @escaping (Date) -> Content) {
        self.fps = fps
        self.content = content
    }

    var body: some View {
        let paused = !isVisible || scenePhase != .active
        TimelineView(.animation(minimumInterval: 1.0 / max(1.0, fps), paused: paused)) { timeline in
            content(timeline.date)
        }
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
    }
}

private struct PantsPullLoadingView: View {
    var compact: Bool = false
    var forcedVariant: LoadingVariant? = nil
    var previewMode: Bool = false
    var mainOnly: Bool = false
    var videoOverlay: Bool = false

    enum LoadingVariant: Int, CaseIterable, Identifiable {
        case panties = 0, bra = 1, dress = 2, towel = 3, dressHead = 4, bikini = 5, stageDangle = 6, airplane = 7
        case halterTop = 8, tubeTop = 9, hoodieUnzip = 10, curtainYank = 11, overallsUnclip = 12
        case subwayWind = 13, pullUpBar = 14, hulaHoop = 15, snaggedSkirt = 16, poolLadder = 17
        case spotlightCape = 18, poleBalance = 19, limboLean = 20, dunkPerch = 21
        case spreaderCuffs = 22, stockadeTease = 23, shibariReveal = 24, poleCuffed = 25, blindfoldLeash = 26, kneelBound = 27
        case peepBooth = 28, catwalkSnap = 29, stuckFrame = 30, poleSpinDrop = 31, turntableDisplay = 32
        case pantiesSidePull = 33, corsetBurst = 34, shirtRip = 35, pastiesPeel = 36, garterPeel = 37, spankBlush = 38
        case auctionPedestal = 39, glassCage = 40, runwaySnag = 41, boardPantsing = 42, ringLightLive = 43, stageStocks = 44
        case xFrameStrip = 45, doubleBarStar = 46, strappadoHoist = 47, chairTied = 48, pulleyDrop = 49, modestySash = 50
        case doubleYank = 51, scissorsSnip = 52, skirtRipHalves = 53, wedgieSnap = 54, heartStamp = 55, dressTuckPantsed = 56
        case airplaneCropTop = 57, airplaneSweater = 58, airplaneTShirt = 59, airplaneBra = 60
        case lockerHallway = 61
        case elevatorReveal = 62, treadmillShuffle = 63, waitressTray = 64, cartPush = 65
        case afroHoldup = 66
        case afroTwerk = 67
        case streetDressTie = 68
        case blindfoldWaddle = 69
        case classroomAnkleSquats = 70

        var isAirplaneVariant: Bool {
            switch self {
            case .airplane, .airplaneCropTop, .airplaneSweater, .airplaneTShirt, .airplaneBra:
                return true
            default:
                return false
            }
        }
        var isAnklePoolStandout: Bool {
            switch self {
            case .elevatorReveal, .treadmillShuffle, .waitressTray, .cartPush, .afroHoldup, .afroTwerk, .streetDressTie, .blindfoldWaddle, .classroomAnkleSquats:
                return true
            default:
                return false
            }
        }
        var isMainAnimation: Bool {
            switch self {
            case .airplane, .airplaneCropTop, .airplaneSweater, .airplaneTShirt, .airplaneBra,
                 .lockerHallway, .treadmillShuffle, .waitressTray, .afroHoldup, .afroTwerk, .streetDressTie, .blindfoldWaddle, .classroomAnkleSquats:
                return true
            default:
                return false
            }
        }
        var isFullBleed: Bool {
            isMainAnimation
        }
        var isWidescreen: Bool {
            isAirplaneVariant
        }
        var isTall: Bool {
            switch self {
            case .panties, .bra, .dress, .towel, .dressHead, .bikini,
                 .halterTop, .tubeTop, .hoodieUnzip, .curtainYank, .overallsUnclip,
                 .pantiesSidePull, .corsetBurst, .shirtRip, .pastiesPeel, .garterPeel,
                 .spankBlush, .doubleYank, .scissorsSnip, .skirtRipHalves, .wedgieSnap,
                 .heartStamp, .dressTuckPantsed:
                return false
            default:
                return true
            }
        }

        static let prefKey = "vf_boot_pref_raw"
        static let favsKey = "vf_boot_favs_csv"
        static let lastBufferKey = "vf_last_video_buffer_variant"
        static let mainFullBleedVariants: [LoadingVariant] = [
            .airplane, .airplaneCropTop, .airplaneSweater, .airplaneTShirt, .airplaneBra,
            .lockerHallway, .treadmillShuffle, .waitressTray,
            .afroHoldup, .afroTwerk, .streetDressTie, .blindfoldWaddle, .classroomAnkleSquats
        ]
        static func nextMainForVideoBuffer() -> LoadingVariant {
            let defaults = UserDefaults.standard
            let prefRaw = defaults.object(forKey: prefKey) as? Int ?? -1
            let favs = parseFavorites(defaults.string(forKey: favsKey) ?? "")
            let mainSet = Set(mainFullBleedVariants)
            if prefRaw >= 0, let locked = LoadingVariant(rawValue: prefRaw), mainSet.contains(locked) {
                return locked
            }
            let favMain = mainFullBleedVariants.filter { favs.contains($0.rawValue) }
            let pool = favMain.isEmpty ? mainFullBleedVariants : favMain
            let last = defaults.object(forKey: lastBufferKey) as? Int ?? -1
            let choices = pool.count > 1 ? pool.filter { $0.rawValue != last } : pool
            let picked = choices.randomElement() ?? pool.first ?? .lockerHallway
            defaults.set(picked.rawValue, forKey: lastBufferKey)
            return picked
        }
        var id: Int { rawValue }

        var category: String {
            switch self {
            case .panties, .bra, .dress, .towel, .dressHead, .bikini, .stageDangle, .airplane,
                 .airplaneCropTop, .airplaneSweater, .airplaneTShirt, .airplaneBra,
                 .elevatorReveal, .treadmillShuffle, .waitressTray, .cartPush, .afroHoldup, .afroTwerk:
                return "Original"
            case .halterTop, .tubeTop, .hoodieUnzip, .curtainYank, .overallsUnclip,
                 .pantiesSidePull, .corsetBurst, .shirtRip, .pastiesPeel, .garterPeel,
                 .spankBlush, .doubleYank, .scissorsSnip, .skirtRipHalves, .wedgieSnap,
                 .heartStamp, .dressTuckPantsed:
                return "Close-Ups"
            case .subwayWind, .pullUpBar, .hulaHoop, .snaggedSkirt, .poolLadder,
                 .spotlightCape, .poleBalance, .limboLean, .dunkPerch:
                return "Stage & Prank"
            case .spreaderCuffs, .stockadeTease, .shibariReveal, .poleCuffed, .blindfoldLeash,
                 .kneelBound, .xFrameStrip, .doubleBarStar, .strappadoHoist, .chairTied,
                 .pulleyDrop, .modestySash:
                return "Restraint"
            case .peepBooth, .catwalkSnap, .stuckFrame, .poleSpinDrop, .turntableDisplay,
                 .auctionPedestal, .glassCage, .runwaySnag, .boardPantsing, .ringLightLive,
                 .stageStocks:
                return "Humiliation"
            }
        }

        static func parseFavorites(_ csv: String) -> Set<Int> {
            Set(csv.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) })
        }

        static func encodeFavorites(_ set: Set<Int>) -> String {
            set.sorted().map(String.init).joined(separator: ",")
        }

        var displayName: String {
            switch self {
            case .panties: return "Panties Pull-Down"
            case .bra: return "Bra Pull-Off"
            case .dress: return "Dress Lift"
            case .towel: return "Towel Yank"
            case .dressHead: return "Dress Over Head"
            case .bikini: return "String Bikini Untie"
            case .stageDangle: return "Stage Dangle Dress Lift"
            case .airplane: return "Airplane Challenge Pantsing"
            case .lockerHallway: return "Locker Hallway Pigtails Pantsing"
            case .elevatorReveal: return "Elevator Doors Pantsing"
            case .treadmillShuffle: return "Treadmill Rear-View Pantsing"
            case .waitressTray: return "Waitress Tray Pantsing"
            case .cartPush: return "Shopping Cart Push Pantsing"
            case .afroHoldup: return "Afro Holdup Self-Pantsing"
            case .afroTwerk: return "Afro Holdup Twerk"
            case .streetDressTie: return "Street Dress Over-Head Tie"
            case .blindfoldWaddle: return "Blindfold Shiesty Waddle"
            case .classroomAnkleSquats: return "Classroom Ankle Squats"
            case .airplaneCropTop: return "Airplane Challenge — Crop Top"
            case .airplaneSweater: return "Airplane Challenge — Sweater"
            case .airplaneTShirt: return "Airplane Challenge — T-Shirt"
            case .airplaneBra: return "Airplane Challenge — Bra"
            case .halterTop: return "Halter Bikini Top Untie"
            case .tubeTop: return "Tube Top Tug"
            case .hoodieUnzip: return "Crop Jacket Unzip"
            case .curtainYank: return "Changing Room Curtain Yank"
            case .overallsUnclip: return "Overalls Strap Unclip"
            case .subwayWind: return "Subway Grate Updraft"
            case .pullUpBar: return "Pull-Up Bar Shorts Yank"
            case .hulaHoop: return "Hula Hoop Skirt Drop"
            case .snaggedSkirt: return "Snagged Skirt Hook Catch"
            case .poolLadder: return "Pool Ladder Swimsuit Tug"
            case .spotlightCape: return "Spotlight Stage Wrap Whip"
            case .poleBalance: return "Overhead Pole Balance Strip"
            case .limboLean: return "Limbo Bar Top Lift"
            case .dunkPerch: return "Dunk Tank Perch Reveal"
            case .spreaderCuffs: return "Spreader Bar & Overhead Cuffs"
            case .stockadeTease: return "Stockade Pillory Tease"
            case .shibariReveal: return "Shibari Chest Harness Reveal"
            case .poleCuffed: return "Cuffed to Center Pole"
            case .blindfoldLeash: return "Blindfold & Collar Leash Tug"
            case .kneelBound: return "Kneeling Wrists-Behind-Back"
            case .peepBooth: return "Peep-Show Glass Shutter"
            case .catwalkSnap: return "Catwalk Strap Snap"
            case .stuckFrame: return "Stuck in Frame Rear Strip"
            case .poleSpinDrop: return "Stripper Pole Wrap Drop"
            case .turntableDisplay: return "Spotlight Turntable Display"
            case .pantiesSidePull: return "Panties Side-Pull Shift"
            case .corsetBurst: return "Corset Unlace & Burst"
            case .shirtRip: return "Shirt Rip Torn Seam"
            case .pastiesPeel: return "X-Tape Pasties Peel"
            case .garterPeel: return "Garter Clips & Stocking Peel"
            case .spankBlush: return "Spank Blush Rear Tease"
            case .auctionPedestal: return "Auction Pedestal Strip"
            case .glassCage: return "Glass Display Cage Strip"
            case .runwaySnag: return "Runway Stanchion Snag"
            case .boardPantsing: return "Front-of-Room Board Pantsing"
            case .ringLightLive: return "Live-Stream Ring-Light Reveal"
            case .stageStocks: return "Stage Stocks Kneeling Display"
            case .xFrameStrip: return "X-Frame Cross Strip"
            case .doubleBarStar: return "Double-Bar Immobilized Star"
            case .strappadoHoist: return "Strappado High Hoist Strip"
            case .chairTied: return "Chair-Tied Wide-Open Reveal"
            case .pulleyDrop: return "Pulley Hoist Dress-Drop"
            case .modestySash: return "Overhead Bar Sash Rip"
            case .doubleYank: return "Double-Yank Top & Panties"
            case .scissorsSnip: return "Scissors Bikini Snip-Off"
            case .skirtRipHalves: return "Tear-Away Skirt Rip"
            case .wedgieSnap: return "Thong Snap-Up Rear View"
            case .heartStamp: return "Body-Mark Heart Stamp Flash"
            case .dressTuckPantsed: return "Dress-Tucked & Pantsed Rear"
            }
        }

        static func preferredOrDefault() -> LoadingVariant {
            let defaults = UserDefaults.standard
            let pref = defaults.object(forKey: prefKey) as? Int ?? -1
            if pref >= 0, let chosen = LoadingVariant(rawValue: pref) {
                return chosen
            }
            let favs = parseFavorites(defaults.string(forKey: favsKey) ?? "")
            if !favs.isEmpty && (pref == -2 || pref == -1) {
                if let firstFav = Self.allCases.first(where: { favs.contains($0.rawValue) }) {
                    return firstFav
                }
            }
            return Self.allCases.first ?? .panties
        }

        static func nextRandom() -> LoadingVariant {
            let defaults = UserDefaults.standard
            let pref = defaults.object(forKey: prefKey) as? Int ?? -1
            if pref >= 0, let chosen = LoadingVariant(rawValue: pref) {
                return chosen
            }
            var pool = Array(Self.allCases)
            let favs = parseFavorites(defaults.string(forKey: favsKey) ?? "")
            if !favs.isEmpty && (pref == -2 || pref == -1) {
                let favPool = pool.filter { favs.contains($0.rawValue) }
                if !favPool.isEmpty { pool = favPool }
            }
            let key = "vf_boot_variant"
            let last = defaults.object(forKey: key) as? Int ?? -1
            let choices = pool.count > 1 ? pool.filter { $0.rawValue != last } : pool
            let picked = choices.randomElement() ?? pool.first ?? .panties
            defaults.set(picked.rawValue, forKey: key)
            return picked
        }
    }

    @State private var pulled = false
    @State private var variant: LoadingVariant

    init(
        compact: Bool = false,
        forcedVariant: LoadingVariant? = nil,
        previewMode: Bool = false,
        mainOnly: Bool = false,
        videoOverlay: Bool = false
    ) {
        self.compact = compact
        self.forcedVariant = forcedVariant
        self.previewMode = previewMode
        self.mainOnly = mainOnly
        self.videoOverlay = videoOverlay
        _variant = State(initialValue: forcedVariant ?? (mainOnly ? LoadingVariant.nextMainForVideoBuffer() : LoadingVariant.nextRandom()))
    }
    private var activeVariant: LoadingVariant {
        let resolved = forcedVariant ?? variant
        if mainOnly && !resolved.isMainAnimation {
            return .lockerHallway
        }
        return resolved
    }

    private var isTallVariant: Bool { activeVariant.isTall }
    private let bg = Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)
    private let pink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)

    var body: some View {
        Group {
            if activeVariant.isFullBleed {
                fullBleedBody
            } else {
                ZStack {
                    if !compact && !previewMode {
                        bg.ignoresSafeArea()
                RadialGradient(
                    colors: [pink.opacity(0.16), .clear],
                    center: .center,
                    startRadius: 8,
                    endRadius: 170
                )
                .ignoresSafeArea()
            }

            VStack(spacing: compact ? 0 : 14) {
                ZStack {
                    if activeVariant == .panties {
                        // Unified compositingGroup prevents overlapping strokes from multiplying/brightening
                        Group {
                            Path { p in
                                p.move(to: CGPoint(x: 40, y: 12))
                                p.addCurve(to: CGPoint(x: 31, y: 44), control1: CGPoint(x: 42, y: 24), control2: CGPoint(x: 38, y: 32))
                                p.addCurve(to: CGPoint(x: 33, y: 116), control1: CGPoint(x: 24, y: 56), control2: CGPoint(x: 26, y: 78))

                                p.move(to: CGPoint(x: 80, y: 12))
                                p.addCurve(to: CGPoint(x: 89, y: 44), control1: CGPoint(x: 78, y: 24), control2: CGPoint(x: 82, y: 32))
                                p.addCurve(to: CGPoint(x: 87, y: 116), control1: CGPoint(x: 96, y: 56), control2: CGPoint(x: 94, y: 78))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 45, y: 55))
                                p.addCurve(to: CGPoint(x: 57, y: 71), control1: CGPoint(x: 49, y: 61), control2: CGPoint(x: 54, y: 66))
                                p.move(to: CGPoint(x: 75, y: 55))
                                p.addCurve(to: CGPoint(x: 63, y: 71), control1: CGPoint(x: 71, y: 61), control2: CGPoint(x: 66, y: 66))
                            }
                            .stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 57, y: 71))
                                p.addQuadCurve(to: CGPoint(x: 63, y: 71), control: CGPoint(x: 60, y: 73))
                                p.move(to: CGPoint(x: 57, y: 71))
                                p.addCurve(to: CGPoint(x: 50, y: 116), control1: CGPoint(x: 55, y: 86), control2: CGPoint(x: 52, y: 100))
                                p.move(to: CGPoint(x: 63, y: 71))
                                p.addCurve(to: CGPoint(x: 70, y: 116), control1: CGPoint(x: 65, y: 86), control2: CGPoint(x: 68, y: 100))
                            }
                            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 2.1, lineCap: .round))

                            Circle()
                                .fill(Color.white)
                                .frame(width: 2.8, height: 2.8)
                                .position(x: 60, y: 30)
                        }
                        .compositingGroup()
                        .opacity(0.45)
                        .rotationEffect(.degrees(pulled ? 3.0 : -3.0))
                        .offset(x: pulled ? 1.8 : -1.8)

                        HStack(spacing: 88) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 13, weight: .bold))
                            Image(systemName: "arrow.down")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundStyle(pink)
                        .opacity(pulled ? 0.9 : 0.15)
                        .offset(y: pulled ? 10 : -10)

                        // Sliding minimalist pink panties with bunched scrunch folds + hands
                        ZStack {
                            MinimalPantiesShape()
                                .fill(pink.opacity(0.22))
                            MinimalPantiesShape()
                                .stroke(pink, style: StrokeStyle(lineWidth: 2.7, lineJoin: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 27, y: 50))
                                p.addQuadCurve(to: CGPoint(x: 93, y: 50), control: CGPoint(x: 60, y: 58))
                                p.move(to: CGPoint(x: 59.5, y: 53))
                                p.addLine(to: CGPoint(x: 57.5, y: 57))
                                p.move(to: CGPoint(x: 60.5, y: 53))
                                p.addLine(to: CGPoint(x: 62.5, y: 57))
                            }
                            .stroke(Color.white.opacity(0.78), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 36, y: 55))
                                p.addQuadCurve(to: CGPoint(x: 60, y: 55), control: CGPoint(x: 48, y: 58))
                                p.addQuadCurve(to: CGPoint(x: 84, y: 55), control: CGPoint(x: 72, y: 58))
                                p.move(to: CGPoint(x: 44, y: 61))
                                p.addQuadCurve(to: CGPoint(x: 60, y: 61), control: CGPoint(x: 52, y: 64))
                                p.addQuadCurve(to: CGPoint(x: 76, y: 61), control: CGPoint(x: 68, y: 64))
                            }
                            .stroke(Color.white.opacity(pulled ? 0.85 : 0.0), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                            Circle()
                                .fill(Color.white)
                                .frame(width: 4, height: 4)
                                .position(x: 60, y: 52)
                        }
                        .scaleEffect(x: pulled ? 1.07 : 1.0, y: pulled ? 0.54 : 1.0, anchor: .center)
                        .offset(y: pulled ? 30 : 0)

                        MinimalHandsPair(
                            leftX: 21,
                            rightX: 99,
                            y: 47,
                            leftOffset: CGSize(width: pulled ? -2.0 : 0, height: pulled ? 36.4 : 0),
                            rightOffset: CGSize(width: pulled ? 2.0 : 0, height: pulled ? 36.4 : 0)
                        )
                    } else if activeVariant == .bra {
                        // Unified compositingGroup prevents overlapping strokes from multiplying/brightening
                        Group {
                            Path { p in
                                p.move(to: CGPoint(x: 51, y: 10))
                                p.addLine(to: CGPoint(x: 50, y: 22))
                                p.addCurve(to: CGPoint(x: 22, y: 40), control1: CGPoint(x: 43, y: 26), control2: CGPoint(x: 28, y: 29))
                                p.addLine(to: CGPoint(x: 18, y: 76))

                                p.move(to: CGPoint(x: 69, y: 10))
                                p.addLine(to: CGPoint(x: 70, y: 22))
                                p.addCurve(to: CGPoint(x: 98, y: 40), control1: CGPoint(x: 77, y: 26), control2: CGPoint(x: 92, y: 29))
                                p.addLine(to: CGPoint(x: 102, y: 76))

                                p.move(to: CGPoint(x: 31, y: 67))
                                p.addCurve(to: CGPoint(x: 41, y: 88), control1: CGPoint(x: 36, y: 77), control2: CGPoint(x: 41, y: 83))
                                p.addCurve(to: CGPoint(x: 27, y: 119), control1: CGPoint(x: 39, y: 98), control2: CGPoint(x: 28, y: 106))

                                p.move(to: CGPoint(x: 89, y: 67))
                                p.addCurve(to: CGPoint(x: 79, y: 88), control1: CGPoint(x: 84, y: 77), control2: CGPoint(x: 79, y: 83))
                                p.addCurve(to: CGPoint(x: 93, y: 119), control1: CGPoint(x: 81, y: 98), control2: CGPoint(x: 92, y: 106))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 42, y: 29))
                                p.addQuadCurve(to: CGPoint(x: 58, y: 32), control: CGPoint(x: 51, y: 33))
                                p.move(to: CGPoint(x: 78, y: 29))
                                p.addQuadCurve(to: CGPoint(x: 62, y: 32), control: CGPoint(x: 69, y: 33))
                            }
                            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

                            ZStack {
                                Path { p in
                                    p.move(to: CGPoint(x: 31, y: 44))
                                    p.addCurve(to: CGPoint(x: 58, y: 66), control1: CGPoint(x: 22, y: 67), control2: CGPoint(x: 42, y: 82))
                                    p.addCurve(to: CGPoint(x: 59, y: 50), control1: CGPoint(x: 60, y: 62), control2: CGPoint(x: 60, y: 55))

                                    p.move(to: CGPoint(x: 89, y: 44))
                                    p.addCurve(to: CGPoint(x: 62, y: 66), control1: CGPoint(x: 98, y: 67), control2: CGPoint(x: 78, y: 82))
                                    p.addCurve(to: CGPoint(x: 61, y: 50), control1: CGPoint(x: 60, y: 62), control2: CGPoint(x: 60, y: 55))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                                Circle()
                                    .fill(pink)
                                    .frame(width: 4.6, height: 4.6)
                                    .position(x: 40.5, y: 64.5)
                                Circle()
                                    .fill(pink)
                                    .frame(width: 4.6, height: 4.6)
                                    .position(x: 79.5, y: 64.5)
                            }
                            .scaleEffect(x: pulled ? 1.03 : 1.0, y: pulled ? 0.96 : 1.0, anchor: .center)
                            .offset(y: pulled ? 2.5 : 0)

                            Circle()
                                .fill(Color.white)
                                .frame(width: 2.8, height: 2.8)
                                .position(x: 60, y: 91)
                        }
                        .compositingGroup()
                        .opacity(0.45)
                        .rotationEffect(.degrees(pulled ? 3.0 : -3.0))
                        .offset(x: pulled ? 1.8 : -1.8)

                        HStack(spacing: 88) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 13, weight: .bold))
                            Image(systemName: "arrow.down")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundStyle(pink)
                        .opacity(pulled ? 0.9 : 0.15)
                        .offset(y: pulled ? 10 : -10)

                        // Minimalist fuller pink bra slipping off shoulders & falling + hands
                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 36, y: 27))
                                p.addCurve(to: CGPoint(x: 36, y: 49), control1: CGPoint(x: 35, y: 36), control2: CGPoint(x: 35, y: 43))
                                p.move(to: CGPoint(x: 84, y: 27))
                                p.addCurve(to: CGPoint(x: 84, y: 49), control1: CGPoint(x: 85, y: 36), control2: CGPoint(x: 85, y: 43))
                            }
                            .stroke(pink, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                            MinimalBraShape()
                                .fill(pink.opacity(0.22))
                            MinimalBraShape()
                                .stroke(pink, style: StrokeStyle(lineWidth: 2.7, lineJoin: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 31, y: 57))
                                p.addQuadCurve(to: CGPoint(x: 57, y: 64), control: CGPoint(x: 44, y: 71))
                                p.move(to: CGPoint(x: 89, y: 57))
                                p.addQuadCurve(to: CGPoint(x: 63, y: 64), control: CGPoint(x: 76, y: 71))
                            }
                            .stroke(Color.white.opacity(0.68), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                            Circle()
                                .fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0))
                                .overlay(Circle().stroke(Color.white, lineWidth: 1.15))
                                .frame(width: 4.2, height: 4.2)
                                .position(x: 35.4, y: 36.5)
                            Circle()
                                .fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0))
                                .overlay(Circle().stroke(Color.white, lineWidth: 1.15))
                                .frame(width: 4.2, height: 4.2)
                                .position(x: 84.6, y: 36.5)

                            Path { p in
                                p.move(to: CGPoint(x: 59.5, y: 62))
                                p.addLine(to: CGPoint(x: 57.5, y: 66))
                                p.move(to: CGPoint(x: 60.5, y: 62))
                                p.addLine(to: CGPoint(x: 62.5, y: 66))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.15, lineCap: .round))

                            Circle()
                                .fill(Color.white)
                                .frame(width: 4.0, height: 4.0)
                                .position(x: 60, y: 61)
                        }
                        .scaleEffect(pulled ? 0.96 : 1.0)
                        .rotationEffect(.degrees(pulled ? -5 : 0))
                        .opacity(pulled ? 0.92 : 1.0)
                        .offset(y: pulled ? 42 : 0)

                        MinimalHandsPair(
                            leftX: 21,
                            rightX: 99,
                            y: 52,
                            leftOffset: CGSize(width: pulled ? 1.5 : 0, height: pulled ? 44.5 : 0),
                            rightOffset: CGSize(width: pulled ? -1.5 : 0, height: pulled ? 39.5 : 0)
                        )
                    } else if activeVariant == .dress {
                        // Unified compositingGroup prevents overlapping strokes from multiplying/brightening
                        Group {
                            Path { p in
                                p.move(to: CGPoint(x: 40, y: 12))
                                p.addCurve(to: CGPoint(x: 31, y: 44), control1: CGPoint(x: 42, y: 24), control2: CGPoint(x: 38, y: 32))
                                p.addCurve(to: CGPoint(x: 33, y: 116), control1: CGPoint(x: 24, y: 56), control2: CGPoint(x: 26, y: 78))

                                p.move(to: CGPoint(x: 80, y: 12))
                                p.addCurve(to: CGPoint(x: 89, y: 44), control1: CGPoint(x: 78, y: 24), control2: CGPoint(x: 82, y: 32))
                                p.addCurve(to: CGPoint(x: 87, y: 116), control1: CGPoint(x: 96, y: 56), control2: CGPoint(x: 94, y: 78))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 45, y: 55))
                                p.addCurve(to: CGPoint(x: 57, y: 71), control1: CGPoint(x: 49, y: 61), control2: CGPoint(x: 54, y: 66))
                                p.move(to: CGPoint(x: 75, y: 55))
                                p.addCurve(to: CGPoint(x: 63, y: 71), control1: CGPoint(x: 71, y: 61), control2: CGPoint(x: 66, y: 66))
                            }
                            .stroke(Color(white: 0.94), style: StrokeStyle(lineWidth: 2.1, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 60, y: 65))
                                p.addLine(to: CGPoint(x: 60, y: 71))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 57, y: 71))
                                p.addQuadCurve(to: CGPoint(x: 63, y: 71), control: CGPoint(x: 60, y: 73))
                                p.move(to: CGPoint(x: 57, y: 71))
                                p.addCurve(to: CGPoint(x: 50, y: 116), control1: CGPoint(x: 55, y: 86), control2: CGPoint(x: 52, y: 100))
                                p.move(to: CGPoint(x: 63, y: 71))
                                p.addCurve(to: CGPoint(x: 70, y: 116), control1: CGPoint(x: 65, y: 86), control2: CGPoint(x: 68, y: 100))
                            }
                            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 2.1, lineCap: .round))

                            Circle()
                                .fill(Color.white)
                                .frame(width: 2.8, height: 2.8)
                                .position(x: 60, y: 30)
                        }
                        .compositingGroup()
                        .opacity(0.45)
                        .rotationEffect(.degrees(pulled ? 3.0 : -3.0))
                        .offset(x: pulled ? 1.8 : -1.8)

                        HStack(spacing: 88) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .bold))
                            Image(systemName: "arrow.up")
                                .font(.system(size: 13, weight: .bold))
                        }
                        .foregroundStyle(pink)
                        .opacity(pulled ? 0.9 : 0.15)
                        .offset(y: pulled ? -6 : 12)

                        // Minimalist pink dress/skirt pulled up + gripping hands
                        ZStack {
                            MinimalDressShape()
                                .fill(pink.opacity(0.22))
                            MinimalDressShape()
                                .stroke(pink, style: StrokeStyle(lineWidth: 2.7, lineJoin: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 35, y: 42))
                                p.addQuadCurve(to: CGPoint(x: 85, y: 42), control: CGPoint(x: 60, y: 47))
                            }
                            .stroke(Color.white.opacity(0.55), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 32, y: 62))
                                p.addQuadCurve(to: CGPoint(x: 60, y: 62), control: CGPoint(x: 46, y: 58))
                                p.addQuadCurve(to: CGPoint(x: 88, y: 62), control: CGPoint(x: 74, y: 58))
                                p.move(to: CGPoint(x: 29, y: 73))
                                p.addQuadCurve(to: CGPoint(x: 60, y: 73), control: CGPoint(x: 45, y: 69))
                                p.addQuadCurve(to: CGPoint(x: 91, y: 73), control: CGPoint(x: 75, y: 69))
                            }
                            .stroke(Color.white.opacity(pulled ? 0.85 : 0.0), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                        }
                        .scaleEffect(x: pulled ? 0.92 : 1.0, y: pulled ? 0.56 : 1.0, anchor: .top)
                        .offset(y: pulled ? -14 : 0)

                        MinimalHandsPair(
                            leftX: 17,
                            rightX: 103,
                            y: 79,
                            leftOffset: CGSize(width: pulled ? 2.6 : 0, height: pulled ? -36.9 : 0),
                            rightOffset: CGSize(width: pulled ? -2.6 : 0, height: pulled ? -36.9 : 0)
                        )
                    } else if activeVariant == .towel {
                        // Unified compositingGroup prevents overlapping strokes from multiplying/brightening
                        Group {
                            Path { p in
                                p.move(to: CGPoint(x: 54, y: 4))
                                p.addLine(to: CGPoint(x: 53, y: 14))
                                p.addCurve(to: CGPoint(x: 34, y: 26), control1: CGPoint(x: 48, y: 18), control2: CGPoint(x: 39, y: 20))
                                p.addCurve(to: CGPoint(x: 31, y: 86), control1: CGPoint(x: 30, y: 35), control2: CGPoint(x: 30, y: 58))

                                p.move(to: CGPoint(x: 66, y: 4))
                                p.addLine(to: CGPoint(x: 67, y: 14))
                                p.addCurve(to: CGPoint(x: 86, y: 26), control1: CGPoint(x: 72, y: 18), control2: CGPoint(x: 81, y: 20))
                                p.addCurve(to: CGPoint(x: 89, y: 86), control1: CGPoint(x: 90, y: 35), control2: CGPoint(x: 90, y: 58))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 45, y: 53))
                                p.addCurve(to: CGPoint(x: 46, y: 58), control1: CGPoint(x: 46, y: 55), control2: CGPoint(x: 46, y: 57))
                                p.addCurve(to: CGPoint(x: 34, y: 92), control1: CGPoint(x: 40, y: 67), control2: CGPoint(x: 33, y: 76))
                                p.addCurve(to: CGPoint(x: 41, y: 128), control1: CGPoint(x: 35, y: 104), control2: CGPoint(x: 38, y: 115))

                                p.move(to: CGPoint(x: 75, y: 53))
                                p.addCurve(to: CGPoint(x: 74, y: 58), control1: CGPoint(x: 74, y: 55), control2: CGPoint(x: 74, y: 57))
                                p.addCurve(to: CGPoint(x: 86, y: 92), control1: CGPoint(x: 80, y: 67), control2: CGPoint(x: 87, y: 76))
                                p.addCurve(to: CGPoint(x: 79, y: 128), control1: CGPoint(x: 85, y: 104), control2: CGPoint(x: 82, y: 115))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 46, y: 19))
                                p.addQuadCurve(to: CGPoint(x: 58, y: 21.5), control: CGPoint(x: 53, y: 22))
                                p.move(to: CGPoint(x: 74, y: 19))
                                p.addQuadCurve(to: CGPoint(x: 62, y: 21.5), control: CGPoint(x: 67, y: 22))
                            }
                            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                            ZStack {
                                Path { p in
                                    p.move(to: CGPoint(x: 36, y: 37))
                                    p.addCurve(to: CGPoint(x: 58, y: 47), control1: CGPoint(x: 34, y: 54), control2: CGPoint(x: 50, y: 59))
                                    p.move(to: CGPoint(x: 84, y: 37))
                                    p.addCurve(to: CGPoint(x: 62, y: 47), control1: CGPoint(x: 86, y: 54), control2: CGPoint(x: 70, y: 59))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 57, y: 38))
                                    p.addCurve(to: CGPoint(x: 57, y: 49), control1: CGPoint(x: 59, y: 43), control2: CGPoint(x: 59, y: 46))
                                    p.move(to: CGPoint(x: 63, y: 38))
                                    p.addCurve(to: CGPoint(x: 63, y: 49), control1: CGPoint(x: 61, y: 43), control2: CGPoint(x: 61, y: 46))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                                Circle()
                                    .fill(pink)
                                    .frame(width: 4.6, height: 4.6)
                                    .position(x: 43.5, y: 48.5)
                                Circle()
                                    .fill(pink)
                                    .frame(width: 4.6, height: 4.6)
                                    .position(x: 76.5, y: 48.5)
                            }
                            .scaleEffect(x: pulled ? 1.03 : 1.0, y: pulled ? 0.97 : 1.0, anchor: .center)
                            .offset(x: pulled ? 2.4 : 0, y: pulled ? 0.8 : 0)

                            Path { p in
                                p.move(to: CGPoint(x: 52, y: 82))
                                p.addCurve(to: CGPoint(x: 58, y: 94), control1: CGPoint(x: 54, y: 86), control2: CGPoint(x: 56, y: 90))
                                p.move(to: CGPoint(x: 68, y: 82))
                                p.addCurve(to: CGPoint(x: 62, y: 94), control1: CGPoint(x: 66, y: 86), control2: CGPoint(x: 64, y: 90))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 60, y: 89))
                                p.addLine(to: CGPoint(x: 60, y: 94))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 58, y: 94))
                                p.addQuadCurve(to: CGPoint(x: 62, y: 94), control: CGPoint(x: 60, y: 96))
                                p.move(to: CGPoint(x: 58, y: 94))
                                p.addCurve(to: CGPoint(x: 54, y: 128), control1: CGPoint(x: 57, y: 105), control2: CGPoint(x: 56, y: 116))
                                p.move(to: CGPoint(x: 62, y: 94))
                                p.addCurve(to: CGPoint(x: 66, y: 128), control1: CGPoint(x: 63, y: 105), control2: CGPoint(x: 64, y: 116))
                            }
                            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.9, lineCap: .round))

                            Circle()
                                .fill(Color.white)
                                .frame(width: 2.4, height: 2.4)
                                .position(x: 60, y: 61)
                        }
                        .compositingGroup()
                        .opacity(0.45)
                        .rotationEffect(.degrees(pulled ? 3.0 : -3.0))
                        .offset(x: pulled ? 1.8 : -1.8)

                        Image(systemName: "arrow.down.right")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(pink)
                            .opacity(pulled ? 0.9 : 0.15)
                            .offset(x: pulled ? 45 : 33, y: pulled ? -6 : -14)

                        // Slim, long, hourglass-contoured pink towel
                        ZStack {
                            MinimalTowelShape()
                                .fill(pink.opacity(0.34))
                            MinimalTowelShape()
                                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 36, y: 40.5))
                                p.addQuadCurve(to: CGPoint(x: 84, y: 40.5), control: CGPoint(x: 60, y: 45.5))
                            }
                            .stroke(Color.white.opacity(0.74), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 36.5, y: 43.8))
                                p.addQuadCurve(to: CGPoint(x: 83.5, y: 43.8), control: CGPoint(x: 60, y: 48.6))
                            }
                            .stroke(Color.white.opacity(0.38), style: StrokeStyle(lineWidth: 1.05, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 62, y: 45))
                                p.addLine(to: CGPoint(x: 65, y: 62))
                                p.move(to: CGPoint(x: 46, y: 59))
                                p.addQuadCurve(to: CGPoint(x: 74, y: 59), control: CGPoint(x: 60, y: 63))
                            }
                            .stroke(Color.white.opacity(0.36), style: StrokeStyle(lineWidth: 1.2, lineCap: .round))
                        }
                        .scaleEffect(x: pulled ? 0.84 : 1.0, y: pulled ? 0.94 : 1.0, anchor: .topTrailing)
                        .rotationEffect(.degrees(pulled ? 14 : 0), anchor: .topTrailing)
                        .opacity(pulled ? 0.26 : 1.0)
                        .offset(x: pulled ? 34 : 0, y: pulled ? 16 : 0)

                        // Translucent hand without stroke overlap
                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 89, y: 35))
                                p.addCurve(to: CGPoint(x: 78, y: 37), control1: CGPoint(x: 87, y: 33), control2: CGPoint(x: 81, y: 34))
                                p.addLine(to: CGPoint(x: 77, y: 44))
                                p.addCurve(to: CGPoint(x: 89, y: 43), control1: CGPoint(x: 80, y: 46), control2: CGPoint(x: 86, y: 46))
                                p.closeSubpath()
                            }
                            .fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0))
                            Path { p in
                                p.move(to: CGPoint(x: 89, y: 35))
                                p.addCurve(to: CGPoint(x: 78, y: 37), control1: CGPoint(x: 87, y: 33), control2: CGPoint(x: 81, y: 34))
                                p.addLine(to: CGPoint(x: 77, y: 44))
                                p.addCurve(to: CGPoint(x: 89, y: 43), control1: CGPoint(x: 80, y: 46), control2: CGPoint(x: 86, y: 46))
                                p.closeSubpath()
                                p.move(to: CGPoint(x: 84, y: 36))
                                p.addLine(to: CGPoint(x: 79, y: 38))
                                p.move(to: CGPoint(x: 84, y: 39.5))
                                p.addLine(to: CGPoint(x: 78.5, y: 40.5))
                                p.move(to: CGPoint(x: 84, y: 43))
                                p.addLine(to: CGPoint(x: 79, y: 43))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                        }
                        .compositingGroup()
                        .opacity(pulled ? 0.22 : 0.46)
                        .offset(x: pulled ? 34 : 0, y: pulled ? 16 : 0)
                    } else if activeVariant == .dressHead {
                        // Taller woman silhouette with visible shoulders, jiggling breasts, V-line & thighs
                        Group {
                            Path { p in
                                p.move(to: CGPoint(x: 43, y: 61))
                                p.addCurve(to: CGPoint(x: 45, y: 76), control1: CGPoint(x: 44, y: 68), control2: CGPoint(x: 45, y: 73))
                                p.addCurve(to: CGPoint(x: 34, y: 109), control1: CGPoint(x: 39, y: 85), control2: CGPoint(x: 33, y: 94))
                                p.addCurve(to: CGPoint(x: 39, y: 131), control1: CGPoint(x: 35, y: 117), control2: CGPoint(x: 37, y: 124))

                                p.move(to: CGPoint(x: 77, y: 61))
                                p.addCurve(to: CGPoint(x: 75, y: 76), control1: CGPoint(x: 76, y: 68), control2: CGPoint(x: 75, y: 73))
                                p.addCurve(to: CGPoint(x: 86, y: 109), control1: CGPoint(x: 81, y: 85), control2: CGPoint(x: 87, y: 94))
                                p.addCurve(to: CGPoint(x: 81, y: 131), control1: CGPoint(x: 85, y: 117), control2: CGPoint(x: 83, y: 124))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                            ZStack {
                                Path { p in
                                    p.move(to: CGPoint(x: 36, y: 43))
                                    p.addCurve(to: CGPoint(x: 58, y: 54), control1: CGPoint(x: 34, y: 61), control2: CGPoint(x: 50, y: 67))
                                    p.move(to: CGPoint(x: 84, y: 43))
                                    p.addCurve(to: CGPoint(x: 62, y: 54), control1: CGPoint(x: 86, y: 61), control2: CGPoint(x: 70, y: 67))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 58.5, y: 44))
                                    p.addCurve(to: CGPoint(x: 58.5, y: 56), control1: CGPoint(x: 59.3, y: 49), control2: CGPoint(x: 59.3, y: 53))
                                    p.move(to: CGPoint(x: 61.5, y: 44))
                                    p.addCurve(to: CGPoint(x: 61.5, y: 56), control1: CGPoint(x: 60.7, y: 49), control2: CGPoint(x: 60.7, y: 53))
                                }
                                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                                Circle()
                                    .fill(pink)
                                    .frame(width: 4.6, height: 4.6)
                                    .position(x: 45.5, y: 55.5)
                                Circle()
                                    .fill(pink)
                                    .frame(width: 4.6, height: 4.6)
                                    .position(x: 74.5, y: 55.5)
                            }
                            .scaleEffect(x: pulled ? 1.03 : 1.0, y: pulled ? 0.96 : 1.0, anchor: .center)
                            .offset(y: pulled ? 2.5 : 0)

                            Path { p in
                                p.move(to: CGPoint(x: 52, y: 93))
                                p.addCurve(to: CGPoint(x: 58, y: 105), control1: CGPoint(x: 54, y: 97), control2: CGPoint(x: 56, y: 101))
                                p.move(to: CGPoint(x: 68, y: 93))
                                p.addCurve(to: CGPoint(x: 62, y: 105), control1: CGPoint(x: 66, y: 97), control2: CGPoint(x: 64, y: 101))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.1, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 60, y: 100))
                                p.addLine(to: CGPoint(x: 60, y: 105))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.2, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 58, y: 105))
                                p.addQuadCurve(to: CGPoint(x: 62, y: 105), control: CGPoint(x: 60, y: 107))
                                p.move(to: CGPoint(x: 58, y: 105))
                                p.addCurve(to: CGPoint(x: 54, y: 131), control1: CGPoint(x: 57, y: 114), control2: CGPoint(x: 56, y: 122))
                                p.move(to: CGPoint(x: 62, y: 105))
                                p.addCurve(to: CGPoint(x: 66, y: 131), control1: CGPoint(x: 63, y: 114), control2: CGPoint(x: 64, y: 122))
                            }
                            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.9, lineCap: .round))

                            Circle()
                                .fill(Color.white)
                                .frame(width: 2.4, height: 2.4)
                                .position(x: 60, y: 79)
                        }
                        .compositingGroup()
                        .opacity(0.45)
                        .rotationEffect(.degrees(pulled ? 3.0 : -3.0))
                        .offset(x: pulled ? 1.8 : -1.8)

                        // Elongated dress pulled & tied over head (exposing larger breasts below) with arms struggling inside + ruffles
                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 46, y: 2))
                                p.addQuadCurve(to: CGPoint(x: 74, y: 2), control: CGPoint(x: 60, y: 0))
                                p.addCurve(to: CGPoint(x: 85, y: 48), control1: CGPoint(x: 87, y: 13), control2: CGPoint(x: 92, y: 30))
                                p.addQuadCurve(to: CGPoint(x: 35, y: 48), control: CGPoint(x: 60, y: 54))
                                p.addCurve(to: CGPoint(x: 46, y: 2), control1: CGPoint(x: 28, y: 30), control2: CGPoint(x: 33, y: 13))
                                p.closeSubpath()
                            }
                            .fill(pink.opacity(0.28))

                            Path { p in
                                p.move(to: CGPoint(x: 46, y: 2))
                                p.addQuadCurve(to: CGPoint(x: 74, y: 2), control: CGPoint(x: 60, y: 0))
                                p.addCurve(to: CGPoint(x: 85, y: 48), control1: CGPoint(x: 87, y: 13), control2: CGPoint(x: 92, y: 30))
                                p.addQuadCurve(to: CGPoint(x: 35, y: 48), control: CGPoint(x: 60, y: 54))
                                p.addCurve(to: CGPoint(x: 46, y: 2), control1: CGPoint(x: 28, y: 30), control2: CGPoint(x: 33, y: 13))
                                p.closeSubpath()

                                p.move(to: CGPoint(x: 52, y: 2))
                                p.addQuadCurve(to: CGPoint(x: 68, y: 2), control: CGPoint(x: 60, y: 6))
                                p.move(to: CGPoint(x: 55, y: 0))
                                p.addLine(to: CGPoint(x: 60, y: 3))
                                p.addLine(to: CGPoint(x: 65, y: 0))
                            }
                            .stroke(pink, style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 34, y: 23))
                                p.addCurve(to: CGPoint(x: 34, y: 41), control1: CGPoint(x: 28, y: 29), control2: CGPoint(x: 28, y: 36))
                                p.move(to: CGPoint(x: 86, y: 23))
                                p.addCurve(to: CGPoint(x: 86, y: 41), control1: CGPoint(x: 92, y: 29), control2: CGPoint(x: 92, y: 36))
                            }
                            .stroke(Color.white.opacity(0.48), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 40, y: 17))
                                p.addQuadCurve(to: CGPoint(x: 60, y: 17), control: CGPoint(x: 50, y: 13))
                                p.addQuadCurve(to: CGPoint(x: 80, y: 17), control: CGPoint(x: 70, y: 13))
                                p.move(to: CGPoint(x: 35, y: 29))
                                p.addQuadCurve(to: CGPoint(x: 60, y: 29), control: CGPoint(x: 48, y: 25))
                                p.addQuadCurve(to: CGPoint(x: 85, y: 29), control: CGPoint(x: 72, y: 25))
                                p.move(to: CGPoint(x: 36, y: 41))
                                p.addQuadCurve(to: CGPoint(x: 60, y: 41), control: CGPoint(x: 48, y: 45))
                                p.addQuadCurve(to: CGPoint(x: 84, y: 41), control: CGPoint(x: 72, y: 45))
                            }
                            .stroke(Color.white.opacity(0.72), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                            .offset(y: pulled ? -1.5 : 1.0)
                        }
                        .rotationEffect(.degrees(pulled ? 3.5 : -3.5))
                        .scaleEffect(x: pulled ? 1.04 : 0.97, y: 1.0)
                        .offset(x: pulled ? 2.5 : -2.5)
                    } else if activeVariant == .bikini {
                        // Unified compositingGroup matching Panties/Dress silhouette seams (abdomen, navel, V-line, hips, thighs)
                        Group {
                            Path { p in
                                p.move(to: CGPoint(x: 40, y: 12))
                                p.addCurve(to: CGPoint(x: 31, y: 44), control1: CGPoint(x: 42, y: 24), control2: CGPoint(x: 38, y: 32))
                                p.addCurve(to: CGPoint(x: 33, y: 116), control1: CGPoint(x: 24, y: 56), control2: CGPoint(x: 26, y: 78))

                                p.move(to: CGPoint(x: 80, y: 12))
                                p.addCurve(to: CGPoint(x: 89, y: 44), control1: CGPoint(x: 78, y: 24), control2: CGPoint(x: 82, y: 32))
                                p.addCurve(to: CGPoint(x: 87, y: 116), control1: CGPoint(x: 96, y: 56), control2: CGPoint(x: 94, y: 78))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 2.6, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 45, y: 55))
                                p.addCurve(to: CGPoint(x: 57, y: 71), control1: CGPoint(x: 49, y: 61), control2: CGPoint(x: 54, y: 66))
                                p.move(to: CGPoint(x: 75, y: 55))
                                p.addCurve(to: CGPoint(x: 63, y: 71), control1: CGPoint(x: 71, y: 61), control2: CGPoint(x: 66, y: 66))
                            }
                            .stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 60, y: 65))
                                p.addLine(to: CGPoint(x: 60, y: 71))
                            }
                            .stroke(Color.white, style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 57, y: 71))
                                p.addQuadCurve(to: CGPoint(x: 63, y: 71), control: CGPoint(x: 60, y: 73))
                                p.move(to: CGPoint(x: 57, y: 71))
                                p.addCurve(to: CGPoint(x: 50, y: 116), control1: CGPoint(x: 55, y: 86), control2: CGPoint(x: 52, y: 100))
                                p.move(to: CGPoint(x: 63, y: 71))
                                p.addCurve(to: CGPoint(x: 70, y: 116), control1: CGPoint(x: 65, y: 86), control2: CGPoint(x: 68, y: 100))
                            }
                            .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 2.1, lineCap: .round))

                            Circle()
                                .fill(Color.white)
                                .frame(width: 2.8, height: 2.8)
                                .position(x: 60, y: 30)
                        }
                        .compositingGroup()
                        .opacity(0.45)
                        .rotationEffect(.degrees(pulled ? 3.0 : -3.0))
                        .offset(x: pulled ? 1.8 : -1.8)

                        // Outward untie arrows
                        HStack(spacing: 84) {
                            Image(systemName: "arrow.left")
                                .font(.system(size: 12, weight: .bold))
                                .offset(x: pulled ? -6 : 3)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 12, weight: .bold))
                                .offset(x: pulled ? 6 : -3)
                        }
                        .foregroundStyle(pink)
                        .opacity(pulled ? 0.9 : 0.15)
                        .offset(y: -26)

                        // Left side-tie string, bow loop & tails pulling untied
                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 39, y: 50))
                                p.addQuadCurve(to: CGPoint(x: 28, y: 48), control: CGPoint(x: 33.5, y: 49))
                                p.move(to: CGPoint(x: 28, y: 48))
                                p.addCurve(to: CGPoint(x: 26, y: 50), control1: CGPoint(x: 22, y: 43), control2: CGPoint(x: 19, y: 48.5))
                                p.move(to: CGPoint(x: 28, y: 48))
                                p.addCurve(to: CGPoint(x: 19, y: 63), control1: CGPoint(x: 23, y: 52), control2: CGPoint(x: 21, y: 57))
                                p.move(to: CGPoint(x: 28, y: 48))
                                p.addCurve(to: CGPoint(x: 23, y: 66), control1: CGPoint(x: 25, y: 54), control2: CGPoint(x: 25, y: 60))
                            }
                            .stroke(pink, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))

                            Circle()
                                .fill(Color.white)
                                .overlay(Circle().stroke(pink, lineWidth: 1.2))
                                .frame(width: 4.4, height: 4.4)
                                .position(x: 28, y: 48)
                        }
                        .scaleEffect(x: pulled ? 0.94 : 1.0, y: pulled ? 0.80 : 1.0, anchor: .leading)
                        .rotationEffect(.degrees(pulled ? -24 : 0), anchor: .leading)
                        .opacity(pulled ? 0.52 : 1.0)
                        .offset(x: pulled ? -11.5 : 0, y: pulled ? 21 : 0)

                        // Right side-tie string, bow loop & tails pulling untied
                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 81, y: 50))
                                p.addQuadCurve(to: CGPoint(x: 92, y: 48), control: CGPoint(x: 86.5, y: 49))
                                p.move(to: CGPoint(x: 92, y: 48))
                                p.addCurve(to: CGPoint(x: 94, y: 50), control1: CGPoint(x: 98, y: 43), control2: CGPoint(x: 101, y: 48.5))
                                p.move(to: CGPoint(x: 92, y: 48))
                                p.addCurve(to: CGPoint(x: 101, y: 63), control1: CGPoint(x: 97, y: 52), control2: CGPoint(x: 99, y: 57))
                                p.move(to: CGPoint(x: 92, y: 48))
                                p.addCurve(to: CGPoint(x: 97, y: 66), control1: CGPoint(x: 95, y: 54), control2: CGPoint(x: 95, y: 60))
                            }
                            .stroke(pink, style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round))

                            Circle()
                                .fill(Color.white)
                                .overlay(Circle().stroke(pink, lineWidth: 1.2))
                                .frame(width: 4.4, height: 4.4)
                                .position(x: 92, y: 48)
                        }
                        .scaleEffect(x: pulled ? 0.94 : 1.0, y: pulled ? 0.80 : 1.0, anchor: .trailing)
                        .rotationEffect(.degrees(pulled ? 24 : 0), anchor: .trailing)
                        .opacity(pulled ? 0.52 : 1.0)
                        .offset(x: pulled ? 11.5 : 0, y: pulled ? 21 : 0)

                        // Minimalist pink string bikini bottom loosening & sliding off
                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 39, y: 50))
                                p.addQuadCurve(to: CGPoint(x: 81, y: 50), control: CGPoint(x: 60, y: 56))
                                p.addCurve(to: CGPoint(x: 62.5, y: 76), control1: CGPoint(x: 72, y: 60), control2: CGPoint(x: 66, y: 68))
                                p.addQuadCurve(to: CGPoint(x: 57.5, y: 76), control: CGPoint(x: 60, y: 78.5))
                                p.addCurve(to: CGPoint(x: 39, y: 50), control1: CGPoint(x: 54, y: 68), control2: CGPoint(x: 48, y: 60))
                                p.closeSubpath()
                            }
                            .fill(pink.opacity(0.24))

                            Path { p in
                                p.move(to: CGPoint(x: 39, y: 50))
                                p.addQuadCurve(to: CGPoint(x: 81, y: 50), control: CGPoint(x: 60, y: 56))
                                p.addCurve(to: CGPoint(x: 62.5, y: 76), control1: CGPoint(x: 72, y: 60), control2: CGPoint(x: 66, y: 68))
                                p.addQuadCurve(to: CGPoint(x: 57.5, y: 76), control: CGPoint(x: 60, y: 78.5))
                                p.addCurve(to: CGPoint(x: 39, y: 50), control1: CGPoint(x: 54, y: 68), control2: CGPoint(x: 48, y: 60))
                                p.closeSubpath()
                            }
                            .stroke(pink, style: StrokeStyle(lineWidth: 2.6, lineJoin: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 41, y: 52.8))
                                p.addQuadCurve(to: CGPoint(x: 79, y: 52.8), control: CGPoint(x: 60, y: 58))
                            }
                            .stroke(Color.white.opacity(0.72), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 45, y: 58))
                                p.addQuadCurve(to: CGPoint(x: 75, y: 58), control: CGPoint(x: 60, y: 62))
                                p.move(to: CGPoint(x: 51, y: 65))
                                p.addQuadCurve(to: CGPoint(x: 69, y: 65), control: CGPoint(x: 60, y: 68))
                            }
                            .stroke(Color.white.opacity(pulled ? 0.78 : 0.0), style: StrokeStyle(lineWidth: 1.35, lineCap: .round))
                        }
                        .scaleEffect(x: pulled ? 0.96 : 1.0, y: pulled ? 0.76 : 1.0, anchor: .center)
                        .rotationEffect(.degrees(pulled ? 4 : 0))
                        .opacity(pulled ? 0.92 : 1.0)
                        .offset(y: pulled ? 33 : 0)

                        MinimalHandsPair(
                            leftX: 16,
                            rightX: 104,
                            y: 48,
                            leftOffset: CGSize(width: pulled ? -11.5 : 0, height: pulled ? 7.5 : 0),
                            rightOffset: CGSize(width: pulled ? 11.5 : 0, height: pulled ? 7.5 : 0)
                        )
                    } else if activeVariant == .stageDangle {
                        // Stage rigging overhead & stage lip below dangling feet
                        Group {
                            Path { p in
                                p.move(to: CGPoint(x: 42, y: 4))
                                p.addLine(to: CGPoint(x: 78, y: 4))
                            }
                            .stroke(Color.white.opacity(0.34), style: StrokeStyle(lineWidth: 2.0, lineCap: .round))

                            Circle()
                                .fill(pink.opacity(0.88))
                                .frame(width: 4.0, height: 4.0)
                                .position(x: 60, y: 4)

                            Path { p in
                                p.move(to: CGPoint(x: 8, y: 146))
                                p.addQuadCurve(to: CGPoint(x: 112, y: 146), control: CGPoint(x: 60, y: 143))
                            }
                            .stroke(Color.white.opacity(0.28), style: StrokeStyle(lineWidth: 1.6, lineCap: .round))

                            Path { p in
                                p.move(to: CGPoint(x: 16, y: 148.5))
                                p.addQuadCurve(to: CGPoint(x: 104, y: 148.5), control: CGPoint(x: 60, y: 146.2))
                            }
                            .stroke(pink.opacity(0.25), style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

                            Ellipse()
                                .fill(pink.opacity(0.22))
                                .frame(width: 30, height: 4.0)
                                .position(x: 60, y: 146.5)
                                .scaleEffect(x: pulled ? 1.05 : 0.96, y: 1.0)
                                .offset(x: pulled ? -4.5 : 4.0)
                        }

                        // Upward pull arrows beside stage dress
                        HStack(spacing: 82) {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12, weight: .bold))
                            Image(systemName: "arrow.up")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundStyle(pink)
                        .opacity(pulled ? 0.9 : 0.15)
                        .offset(y: pulled ? -10 : 8)

                        // Unified pendulum assembly: ropes + tall fit woman + hair + dress + hands
                        ZStack {
                            Path { p in
                                p.move(to: CGPoint(x: 58.5, y: 4))
                                p.addLine(to: CGPoint(x: 48.5, y: 19))
                                p.move(to: CGPoint(x: 61.5, y: 4))
                                p.addLine(to: CGPoint(x: 71.5, y: 19))
                                p.move(to: CGPoint(x: 46.2, y: 19.5))
                                p.addQuadCurve(to: CGPoint(x: 50.8, y: 19.5), control: CGPoint(x: 48.5, y: 18))
                                p.move(to: CGPoint(x: 69.2, y: 19.5))
                                p.addQuadCurve(to: CGPoint(x: 73.8, y: 19.5), control: CGPoint(x: 71.5, y: 18))
                            }
                            .stroke(pink.opacity(0.76), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))

                            // Unified compositingGroup: natural fit hourglass + flowing hair
                            Group {
                                Path { p in
                                    p.move(to: CGPoint(x: 60, y: 17.8))
                                    p.addCurve(to: CGPoint(x: 50.4, y: 29.5), control1: CGPoint(x: 52.4, y: 17.8), control2: CGPoint(x: 50.2, y: 22.8))
                                    p.addCurve(to: CGPoint(x: 44.8, y: 55.5), control1: CGPoint(x: 49.6, y: 38), control2: CGPoint(x: 46.8, y: 46))

                                    p.move(to: CGPoint(x: 60, y: 17.8))
                                    p.addCurve(to: CGPoint(x: 69.6, y: 29.5), control1: CGPoint(x: 67.6, y: 17.8), control2: CGPoint(x: 69.8, y: 22.8))
                                    p.addCurve(to: CGPoint(x: 75.2, y: 55.5), control1: CGPoint(x: 70.4, y: 38), control2: CGPoint(x: 73.2, y: 46))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 54, y: 21.2))
                                    p.addCurve(to: CGPoint(x: 50.8, y: 43.5), control1: CGPoint(x: 52.4, y: 26.5), control2: CGPoint(x: 52, y: 34.5))
                                    p.addCurve(to: CGPoint(x: 48.2, y: 54.5), control1: CGPoint(x: 50, y: 48.2), control2: CGPoint(x: 49, y: 51.5))
                                    p.move(to: CGPoint(x: 66, y: 21.2))
                                    p.addCurve(to: CGPoint(x: 69.2, y: 43.5), control1: CGPoint(x: 67.6, y: 26.5), control2: CGPoint(x: 68, y: 34.5))
                                    p.addCurve(to: CGPoint(x: 71.8, y: 54.5), control1: CGPoint(x: 70, y: 48.2), control2: CGPoint(x: 71, y: 51.5))
                                    p.move(to: CGPoint(x: 55, y: 21.5))
                                    p.addQuadCurve(to: CGPoint(x: 61.5, y: 21.1), control: CGPoint(x: 58.5, y: 23.6))
                                    p.addQuadCurve(to: CGPoint(x: 65.4, y: 21.9), control: CGPoint(x: 63.8, y: 23.1))
                                }
                                .stroke(Color(white: 0.9), style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))

                                // Raised arms -> toned waist -> smooth natural hips -> athletic thighs, knees, calves & pointed toes
                                Path { p in
                                    p.move(to: CGPoint(x: 48.5, y: 19))
                                    p.addCurve(to: CGPoint(x: 45.2, y: 39), control1: CGPoint(x: 46.5, y: 26), control2: CGPoint(x: 45.5, y: 33))
                                    p.addCurve(to: CGPoint(x: 48.5, y: 66), control1: CGPoint(x: 45, y: 48), control2: CGPoint(x: 47.5, y: 58))
                                    p.addCurve(to: CGPoint(x: 40.5, y: 83.5), control1: CGPoint(x: 44.5, y: 72), control2: CGPoint(x: 40.5, y: 77.5))
                                    p.addCurve(to: CGPoint(x: 46.8, y: 113), control1: CGPoint(x: 40.5, y: 92), control2: CGPoint(x: 43.2, y: 103))
                                    p.addCurve(to: CGPoint(x: 49.2, y: 135), control1: CGPoint(x: 46, y: 122), control2: CGPoint(x: 47.2, y: 129))
                                    p.addCurve(to: CGPoint(x: 50.2, y: 141), control1: CGPoint(x: 49.5, y: 137.5), control2: CGPoint(x: 49.8, y: 139.5))

                                    p.move(to: CGPoint(x: 71.5, y: 19))
                                    p.addCurve(to: CGPoint(x: 74.8, y: 39), control1: CGPoint(x: 73.5, y: 26), control2: CGPoint(x: 74.5, y: 33))
                                    p.addCurve(to: CGPoint(x: 71.5, y: 66), control1: CGPoint(x: 75, y: 48), control2: CGPoint(x: 72.5, y: 58))
                                    p.addCurve(to: CGPoint(x: 79.5, y: 83.5), control1: CGPoint(x: 75.5, y: 72), control2: CGPoint(x: 79.5, y: 77.5))
                                    p.addCurve(to: CGPoint(x: 73.2, y: 113), control1: CGPoint(x: 79.5, y: 92), control2: CGPoint(x: 76.8, y: 103))
                                    p.addCurve(to: CGPoint(x: 70.8, y: 135), control1: CGPoint(x: 74, y: 122), control2: CGPoint(x: 72.8, y: 129))
                                    p.addCurve(to: CGPoint(x: 69.8, y: 141), control1: CGPoint(x: 70.5, y: 137.5), control2: CGPoint(x: 70.2, y: 139.5))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 54.6, y: 25.5))
                                    p.addCurve(to: CGPoint(x: 65.4, y: 25.5), control1: CGPoint(x: 54.6, y: 19.2), control2: CGPoint(x: 65.4, y: 19.2))
                                    p.addCurve(to: CGPoint(x: 60, y: 33.4), control1: CGPoint(x: 65.4, y: 30.6), control2: CGPoint(x: 63, y: 33.4))
                                    p.addCurve(to: CGPoint(x: 54.6, y: 25.5), control1: CGPoint(x: 57, y: 33.4), control2: CGPoint(x: 54.6, y: 30.6))
                                    p.closeSubpath()
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.9, lineCap: .round, lineJoin: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 56.6, y: 33.8))
                                    p.addQuadCurve(to: CGPoint(x: 45.8, y: 38.6), control: CGPoint(x: 51.2, y: 36.8))
                                    p.move(to: CGPoint(x: 63.4, y: 33.8))
                                    p.addQuadCurve(to: CGPoint(x: 74.2, y: 38.6), control: CGPoint(x: 68.8, y: 36.8))
                                }
                                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))

                                // Natural full rounded bust & subtle cleavage
                                Path { p in
                                    p.move(to: CGPoint(x: 45.5, y: 42))
                                    p.addCurve(to: CGPoint(x: 59, y: 51.5), control1: CGPoint(x: 39, y: 54), control2: CGPoint(x: 50.5, y: 62.5))
                                    p.move(to: CGPoint(x: 74.5, y: 42))
                                    p.addCurve(to: CGPoint(x: 61, y: 51.5), control1: CGPoint(x: 81, y: 54), control2: CGPoint(x: 69.5, y: 62.5))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 2.05, lineCap: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 58.4, y: 44))
                                    p.addCurve(to: CGPoint(x: 59, y: 51.8), control1: CGPoint(x: 59.3, y: 47), control2: CGPoint(x: 59.4, y: 49.5))
                                    p.move(to: CGPoint(x: 61.6, y: 44))
                                    p.addCurve(to: CGPoint(x: 61, y: 51.8), control1: CGPoint(x: 60.7, y: 47), control2: CGPoint(x: 60.6, y: 49.5))
                                }
                                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))

                                Circle()
                                    .fill(pink)
                                    .frame(width: 3.9, height: 3.9)
                                    .position(x: 49.5, y: 52.8)
                                Circle()
                                    .fill(pink)
                                    .frame(width: 3.9, height: 3.9)
                                    .position(x: 70.5, y: 52.8)

                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 2.3, height: 2.3)
                                    .position(x: 60, y: 68.5)

                                Path { p in
                                    p.move(to: CGPoint(x: 51.5, y: 76))
                                    p.addCurve(to: CGPoint(x: 58.2, y: 87), control1: CGPoint(x: 53.8, y: 80), control2: CGPoint(x: 56, y: 83.5))
                                    p.move(to: CGPoint(x: 68.5, y: 76))
                                    p.addCurve(to: CGPoint(x: 61.8, y: 87), control1: CGPoint(x: 66.2, y: 80), control2: CGPoint(x: 64, y: 83.5))
                                }
                                .stroke(Color(white: 0.92), style: StrokeStyle(lineWidth: 1.85, lineCap: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 60, y: 83))
                                    p.addLine(to: CGPoint(x: 60, y: 87))
                                }
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 1.1, lineCap: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 58.2, y: 87))
                                    p.addQuadCurve(to: CGPoint(x: 61.8, y: 87), control: CGPoint(x: 60, y: 88.6))
                                    p.move(to: CGPoint(x: 58.2, y: 87))
                                    p.addCurve(to: CGPoint(x: 55.4, y: 113), control1: CGPoint(x: 56.8, y: 96), control2: CGPoint(x: 55.8, y: 104))
                                    p.addCurve(to: CGPoint(x: 53.6, y: 135), control1: CGPoint(x: 55.8, y: 121), control2: CGPoint(x: 55, y: 129))
                                    p.addCurve(to: CGPoint(x: 51.6, y: 141), control1: CGPoint(x: 53.2, y: 138), control2: CGPoint(x: 52.4, y: 140))
                                    p.addQuadCurve(to: CGPoint(x: 50.2, y: 141), control: CGPoint(x: 50.9, y: 142.2))

                                    p.move(to: CGPoint(x: 61.8, y: 87))
                                    p.addCurve(to: CGPoint(x: 64.6, y: 113), control1: CGPoint(x: 63.2, y: 96), control2: CGPoint(x: 64.2, y: 104))
                                    p.addCurve(to: CGPoint(x: 66.4, y: 135), control1: CGPoint(x: 64.2, y: 121), control2: CGPoint(x: 65, y: 129))
                                    p.addCurve(to: CGPoint(x: 68.4, y: 141), control1: CGPoint(x: 66.8, y: 138), control2: CGPoint(x: 67.6, y: 140))
                                    p.addQuadCurve(to: CGPoint(x: 69.8, y: 141), control: CGPoint(x: 69.1, y: 142.2))
                                }
                                .stroke(Color(white: 0.78), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
                            }
                            .compositingGroup()
                            .opacity(0.46)

                            // Form-fitting pink stage dress pulled upward
                            ZStack {
                                Path { p in
                                    p.move(to: CGPoint(x: 45.5, y: 41))
                                    p.addQuadCurve(to: CGPoint(x: 74.5, y: 41), control: CGPoint(x: 60, y: 45.8))
                                    p.addCurve(to: CGPoint(x: 71.5, y: 66), control1: CGPoint(x: 76.5, y: 50), control2: CGPoint(x: 73.5, y: 58))
                                    p.addCurve(to: CGPoint(x: 79, y: 104), control1: CGPoint(x: 76.8, y: 73.5), control2: CGPoint(x: 80.5, y: 81))
                                    p.addQuadCurve(to: CGPoint(x: 41, y: 104), control: CGPoint(x: 60, y: 109.5))
                                    p.addCurve(to: CGPoint(x: 48.5, y: 66), control1: CGPoint(x: 39.5, y: 81), control2: CGPoint(x: 43.2, y: 73.5))
                                    p.addCurve(to: CGPoint(x: 45.5, y: 41), control1: CGPoint(x: 46.5, y: 58), control2: CGPoint(x: 43.5, y: 50))
                                    p.closeSubpath()
                                }
                                .fill(pink.opacity(0.24))

                                Path { p in
                                    p.move(to: CGPoint(x: 45.5, y: 41))
                                    p.addQuadCurve(to: CGPoint(x: 74.5, y: 41), control: CGPoint(x: 60, y: 45.8))
                                    p.addCurve(to: CGPoint(x: 71.5, y: 66), control1: CGPoint(x: 76.5, y: 50), control2: CGPoint(x: 73.5, y: 58))
                                    p.addCurve(to: CGPoint(x: 79, y: 104), control1: CGPoint(x: 76.8, y: 73.5), control2: CGPoint(x: 80.5, y: 81))
                                    p.addQuadCurve(to: CGPoint(x: 41, y: 104), control: CGPoint(x: 60, y: 109.5))
                                    p.addCurve(to: CGPoint(x: 48.5, y: 66), control1: CGPoint(x: 39.5, y: 81), control2: CGPoint(x: 43.2, y: 73.5))
                                    p.addCurve(to: CGPoint(x: 45.5, y: 41), control1: CGPoint(x: 46.5, y: 58), control2: CGPoint(x: 43.5, y: 50))
                                    p.closeSubpath()
                                }
                                .stroke(pink, style: StrokeStyle(lineWidth: 2.4, lineJoin: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 48.5, y: 66))
                                    p.addQuadCurve(to: CGPoint(x: 71.5, y: 66), control: CGPoint(x: 60, y: 69.8))
                                }
                                .stroke(Color.white.opacity(0.60), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))

                                Path { p in
                                    p.move(to: CGPoint(x: 42.5, y: 82))
                                    p.addQuadCurve(to: CGPoint(x: 60, y: 82), control: CGPoint(x: 51, y: 79))
                                    p.addQuadCurve(to: CGPoint(x: 77.5, y: 82), control: CGPoint(x: 69, y: 79))
                                    p.move(to: CGPoint(x: 41.5, y: 94))
                                    p.addQuadCurve(to: CGPoint(x: 60, y: 94), control: CGPoint(x: 50.5, y: 90.5))
                                    p.addQuadCurve(to: CGPoint(x: 78.5, y: 94), control: CGPoint(x: 69.5, y: 90.5))
                                }
                                .stroke(Color.white.opacity(pulled ? 0.78 : 0.0), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
                            }
                            .scaleEffect(x: pulled ? 0.96 : 1.0, y: pulled ? 0.45 : 1.0, anchor: UnitPoint(x: 0.5, y: 41.0 / 164.0))
                            .offset(y: pulled ? -2 : 0)

                            MinimalHandsPair(
                                leftX: 30,
                                rightX: 90,
                                y: 102,
                                leftOffset: CGSize(width: pulled ? 1.6 : 0, height: pulled ? -36.6 : 0),
                                rightOffset: CGSize(width: pulled ? -1.6 : 0, height: pulled ? -36.6 : 0)
                            )
                        }
                        .rotationEffect(.degrees(pulled ? 3.4 : -3.0), anchor: UnitPoint(x: 0.5, y: 4.0 / 164.0))

                        // Little foreground audience watching from below the stage edge
                        ZStack {
                            Group {
                                RoundedRectangle(cornerRadius: 1.1)
                                    .fill(pink.opacity(0.45))
                                    .overlay(RoundedRectangle(cornerRadius: 1.1).stroke(Color.white, lineWidth: 0.9))
                                    .frame(width: 4.2, height: 6.8)
                                    .position(x: 26.1, y: 148.4)
                                RoundedRectangle(cornerRadius: 1.1)
                                    .fill(pink.opacity(0.45))
                                    .overlay(RoundedRectangle(cornerRadius: 1.1).stroke(Color.white, lineWidth: 0.9))
                                    .frame(width: 4.2, height: 6.8)
                                    .position(x: 93.9, y: 148.9)
                            }
                            .opacity(pulled ? 1.0 : 0.38)

                            Path { p in
                                let specs: [(CGFloat, CGFloat, CGFloat)] = [
                                    (16, 152.8, 3.4), (36, 153.4, 3.4), (60, 152.4, 3.6), (84, 153.4, 3.4), (104, 152.8, 3.4)
                                ]
                                for (cx, cy, r) in specs {
                                    let topY = cy + r + 0.3
                                    p.move(to: CGPoint(x: cx - 10, y: 164))
                                    p.addCurve(to: CGPoint(x: cx, y: topY), control1: CGPoint(x: cx - 9, y: topY + 1.5), control2: CGPoint(x: cx - 4.5, y: topY))
                                    p.addCurve(to: CGPoint(x: cx + 10, y: 164), control1: CGPoint(x: cx + 4.5, y: topY), control2: CGPoint(x: cx + 9, y: topY + 1.5))
                                    p.closeSubpath()
                                    p.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                                }
                            }
                            .fill(Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 22.0 / 255.0))

                            Path { p in
                                let specs: [(CGFloat, CGFloat, CGFloat)] = [
                                    (16, 152.8, 3.4), (36, 153.4, 3.4), (60, 152.4, 3.6), (84, 153.4, 3.4), (104, 152.8, 3.4)
                                ]
                                for (cx, cy, r) in specs {
                                    let topY = cy + r + 0.3
                                    p.move(to: CGPoint(x: cx - 10, y: 164))
                                    p.addCurve(to: CGPoint(x: cx, y: topY), control1: CGPoint(x: cx - 9, y: topY + 1.5), control2: CGPoint(x: cx - 4.5, y: topY))
                                    p.addCurve(to: CGPoint(x: cx + 10, y: 164), control1: CGPoint(x: cx + 4.5, y: topY), control2: CGPoint(x: cx + 9, y: topY + 1.5))
                                    p.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                                }
                            }
                            .stroke(Color.white.opacity(0.42), style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))

                            Path { p in
                                for (cx, y) in [(16.0, 150.2), (36.0, 150.8), (60.0, 149.6), (84.0, 150.8), (104.0, 150.2)] {
                                    p.move(to: CGPoint(x: cx - 2.5, y: y))
                                    p.addQuadCurve(to: CGPoint(x: cx + 2.5, y: y), control: CGPoint(x: cx, y: y - 1.2))
                                }
                            }
                            .stroke(pink.opacity(0.58), style: StrokeStyle(lineWidth: 1.0, lineCap: .round))
                        }
                    } else if activeVariant.isAirplaneVariant {
                        AirplaneChallengeSceneView(variant: activeVariant, pink: pink)
                    } else if activeVariant == .lockerHallway {
                        LockerHallwaySceneView(pulled: pulled, pink: pink)
                    } else if activeVariant.isAnklePoolStandout {
                        AnklePoolStandoutSceneView(variant: activeVariant, pink: pink)
                    } else {
                        ExtraLoaderSceneView(variant: activeVariant, pulled: pulled, pink: pink)
                    }

                    // Camera flashes around the subject after the yank (skipped on self-contained widescreen scenes)
                    if !activeVariant.isWidescreen {
                        Group {
                            Image(systemName: "sparkle")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .position(x: 16, y: 22)
                                .scaleEffect(pulled ? 1.15 : 0.25)
                                .opacity(pulled ? 0.95 : 0.0)
                            Image(systemName: "sparkle")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(pink)
                                .position(x: 104, y: 32)
                                .scaleEffect(pulled ? 1.1 : 0.25)
                                .opacity(pulled ? 0.9 : 0.0)
                            Image(systemName: "sparkle")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .position(x: 20, y: isTallVariant ? 118 : 92)
                                .scaleEffect(pulled ? 1.05 : 0.25)
                                .opacity(pulled ? 0.85 : 0.0)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .frame(
                    width: activeVariant.isWidescreen ? 320 : 120,
                    height: activeVariant.isWidescreen ? 180 : (isTallVariant ? 164 : 132)
                )
                .scaleEffect(
                    activeVariant.isWidescreen
                        ? (compact ? 0.62 : (previewMode ? 1.03 : 1.28))
                        : (compact ? 0.72 : (previewMode ? 1.24 : (activeVariant.isMainAnimation ? 2.15 : 1.52)))
                )
                .frame(
                    width: activeVariant.isWidescreen
                        ? (compact ? 204 : (previewMode ? 334 : 390))
                        : (compact ? 92 : (previewMode ? 152 : (activeVariant.isMainAnimation ? 260 : 186))),
                    height: activeVariant.isWidescreen
                        ? (compact ? 116 : (previewMode ? 188 : 230))
                        : (compact ? (isTallVariant ? 122 : 100) : (isTallVariant ? (previewMode ? 206 : 356) : (previewMode ? 166 : 204)))
                )
                .padding(compact ? 8 : 0)
                .background(
                    compact ? AnyShapeStyle(Color.black.opacity(0.45)) : AnyShapeStyle(Color.clear),
                    in: RoundedRectangle(cornerRadius: 16)
                )
                .shadow(color: pink.opacity(0.24), radius: compact ? 8 : 14, y: compact ? 3 : 6)

                if !compact && !previewMode {
                    Text("VIDEO FINDER")
                        .font(.system(size: 12, weight: .bold, design: .rounded))
                        .tracking(2.2)
                        .foregroundStyle(Color.white.opacity(0.72))
                }
            }
        }
            }
        }
        .onAppear {
            withAnimation(.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.72).repeatForever(autoreverses: true)) {
                pulled = true
            }
        }
    }

    @ViewBuilder
    private func fullBleedMainScene(_ v: LoadingVariant) -> some View {
        if v.isAirplaneVariant {
            AirplaneChallengeSceneView(variant: v, pink: pink)
        } else if v == .lockerHallway {
            LockerHallwaySceneView(pulled: pulled, pink: pink)
        } else if v == .treadmillShuffle || v == .waitressTray || v == .afroHoldup || v == .afroTwerk || v == .streetDressTie || v == .blindfoldWaddle || v == .classroomAnkleSquats {
            AnklePoolStandoutSceneView(variant: v, pink: pink)
        } else {
            EmptyView()
        }
    }

    private var fullBleedBody: some View {
        GeometryReader { geo in
            let cw: CGFloat = compact ? min(224, max(164, geo.size.width * 0.74)) : geo.size.width
            let ch: CGFloat = compact ? min(136, max(106, geo.size.height * 0.56)) : geo.size.height
            let side = max(cw, ch)
            let fillScale = side / 320.0

            ZStack {
                if !compact && !previewMode {
                    bg.ignoresSafeArea()
                }
                fullBleedMainScene(activeVariant)
                    .frame(width: 320, height: 320)
                    .scaleEffect(fillScale)
                    .frame(width: side, height: side)
                    .aspectRatio(1, contentMode: .fill)
                    .frame(width: cw, height: ch)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 14 : (previewMode ? 14 : 0)))
                    .shadow(color: pink.opacity(compact ? 0.24 : 0.0), radius: 8, y: 3)

                if !compact && !previewMode && !videoOverlay {
                    VStack {
                        Text("VIDEO FINDER")
                            .font(.system(size: 12, weight: .bold, design: .rounded))
                            .tracking(2.2)
                            .foregroundStyle(Color.white.opacity(0.84))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.46), in: Capsule())
                            .padding(.top, 58)
                        Spacer()
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea(edges: (!compact && !previewMode) ? .all : Edge.Set())
    }
}

// MARK: - Root Content View & Settings Sheet

struct ContentView: View {
    private static let defaultURL = "http://100.66.41.6:8766"

    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("serverURL") private var serverURL: String = ContentView.defaultURL
    @AppStorage("matchFirefoxUA") private var matchFirefoxUA: Bool = false
    @AppStorage("useNativePlayer") private var useNativePlayer: Bool = true
    @AppStorage("requireBiometricLock") private var requireBiometricLock: Bool = false
    @AppStorage("uploadPhotoPath") private var uploadPhotoPath: String = "/api/posts/upload"
    @AppStorage("uploadVideoPath") private var uploadVideoPath: String = "/api/videos/upload"
    @AppStorage("manualFinderToken") private var manualFinderToken: String = ""

    @StateObject private var store: WebViewStore
    @StateObject private var nativePlayer = NativePlayerController()
    @StateObject private var offlineManager = OfflineVideoManager()
    @StateObject private var lockManager = AppLockManager()
    @ObservedObject private var uploadManager = BackgroundUploadManager.shared

    @State private var showOfflineSheetFromError = false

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

    private var effectiveFinderToken: String {
        let manual = manualFinderToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return manual.isEmpty ? store.capturedFinderToken : manual
    }

    var body: some View {
        ZStack {
            Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Discreet top strip: long-press (0.6s) opens Settings without adding browser chrome.
                Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 15.0 / 255.0)
                    .frame(height: 10)
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 0.6) {
                        store.showSettings = true
                    }

                ZStack(alignment: .top) {
                    WebViewContainer(webView: store.webView)
                        .ignoresSafeArea(.container, edges: .bottom)

                    if store.pullRefreshProgress > 0.05 || store.isPullRefreshing {
                        HStack(spacing: 0) {
                            if store.isPullRefreshing {
                                ProgressView()
                                    .scaleEffect(0.85)
                                    .tint(.white)
                            } else {
                                Image(systemName: store.pullRefreshProgress >= 1.0 ? "arrow.clockwise" : "arrow.down")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.white)
                                    .rotationEffect(.degrees(store.pullRefreshProgress >= 1.0 ? 180 : 0))
                            }
                        }
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().stroke(Color.white.opacity(0.15), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                        .scaleEffect(store.isPullRefreshing ? 1.0 : max(0.55, store.pullRefreshProgress))
                        .opacity(store.isPullRefreshing ? 1.0 : Double(min(1.0, store.pullRefreshProgress * 1.25)))
                        .padding(.top, 60)
                        .allowsHitTesting(false)
                        .animation(.easeOut(duration: 0.15), value: store.isPullRefreshing)
                    }
                }
            }

            if store.isLoading && !store.isPullRefreshing && store.errorMessage == nil && nativePlayer.activeRequest == nil {
                PantsPullLoadingView()
                    .transition(.opacity)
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

                    Button {
                        showOfflineSheetFromError = true
                    } label: {
                        Label(
                            offlineManager.items.isEmpty
                                ? "Offline Videos"
                                : "Offline Videos (\(offlineManager.items.count))",
                            systemImage: "arrow.down.circle.fill"
                        )
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .padding(.top, 4)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 20.0 / 255.0))
            }

            // Keep a single persistent NativePlayerOverlayView/AVPlayerLayer alive across PiP so AVPictureInPictureController is never torn down.
            if nativePlayer.activeRequest != nil {
                NativePlayerOverlayView(
                    controller: nativePlayer,
                    offlineManager: offlineManager
                )
                .opacity(nativePlayer.isPiPActive ? 0.01 : 1.0)
                .allowsHitTesting(!nativePlayer.isPiPActive)
                .transition(.scale(scale: 0.92).combined(with: .opacity))
                .zIndex(20)
            }

            // App-switcher privacy blur & optional Face ID lock cover (instant, un-animated on backgrounding).
            if lockManager.isPrivacyCoverVisible || lockManager.isLocked {
                PrivacyCoverOverlayView(
                    isLocked: lockManager.isLocked,
                    isAuthenticating: lockManager.isAuthenticating,
                    authError: lockManager.authError,
                    onUnlock: {
                        lockManager.authenticateIfNeeded(requireBiometricLock: requireBiometricLock)
                    }
                )
                .zIndex(100)
                .transaction { transaction in
                    transaction.animation = nil
                }
            }
        }
        .animation(.spring(response: 0.26, dampingFraction: 0.88), value: nativePlayer.activeRequest != nil)
        .onAppear {
            store.onOpenNativePlayer = { request in
                nativePlayer.open(request)
            }
            store.onPrewarmNativePlayer = { url, startTime, headers in
                nativePlayer.prewarm(url: url, startTime: startTime, headers: headers)
            }
            store.onJSRequestBackgroundUpload = { endpoint, mediaType in
                store.presentNativeMediaPicker(mediaType: mediaType) { files in
                    enqueuePickedFilesForBackgroundUpload(files, endpointOverride: endpoint)
                }
            }
            nativePlayer.onTimeSync = { seconds in
                store.syncNativePlayerProgress(at: seconds)
            }
            nativePlayer.onDismiss = { seconds, resumeInWeb in
                store.syncNativePlayerClosed(at: seconds, resumeInWeb: resumeInWeb)
            }
            nativePlayer.onNativePlaybackStarted = { request in
                if !request.isLocalOfflineFile {
                    let raw = request.url.absoluteString
                    if let jsonData = try? JSONSerialization.data(withJSONObject: [raw]),
                       let jsonStr = String(data: jsonData, encoding: .utf8) {
                        let js = "window.__vfRecordNativeWatch && window.__vfRecordNativeWatch((\(jsonStr))[0]);"
                        store.webView.evaluateJavaScript(js, completionHandler: nil)
                    }
                }
            }
            nativePlayer.onRotateLandscapeWhileInline = {
                store.webView.evaluateJavaScript("window.__vfTryEnterFullscreenFromLandscape && window.__vfTryEnterFullscreenFromLandscape();", completionHandler: nil)
            }
            store.setNativePlayerEnabled(useNativePlayer)
            lockManager.configureInitialState(requireBiometricLock: requireBiometricLock)
            if nativePlayer.activeRequest == nil {
                AppDelegate.enforcePortraitLock()
            }
        }
        .onChange(of: useNativePlayer) { newValue in
            store.setNativePlayerEnabled(newValue)
        }
        .onChange(of: scenePhase) { newPhase in
            lockManager.handleScenePhaseChange(newPhase, requireBiometricLock: requireBiometricLock)
            if (newPhase == .inactive || newPhase == .background) && nativePlayer.activeRequest == nil && store.isMiniplayerPlaying {
                store.prepareWebMiniplayerForBackgroundPiP()
            }
            if newPhase == .active && nativePlayer.activeRequest == nil {
                AppDelegate.enforcePortraitLock()
            }
        }
        .onChange(of: requireBiometricLock) { newValue in
            lockManager.handleToggleChanged(requireBiometricLock: newValue)
        }
        .onOpenURL { incoming in
            guard incoming.scheme?.lowercased() == "videofinder",
                  incoming.host?.lowercased() == "enqueue",
                  let comps = URLComponents(url: incoming, resolvingAgainstBaseURL: false),
                  let rawURL = comps.queryItems?.first(where: { $0.name == "url" })?.value,
                  !rawURL.isEmpty else {
                return
            }
            let priority = comps.queryItems?.first(where: { $0.name == "priority" })?.value == "later" ? "later" : "now"
            let manual = manualFinderToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let tok = manual.isEmpty ? store.capturedFinderToken : manual
            offlineManager.enqueueSharedURLFromExtension(
                rawURL: rawURL,
                priority: priority,
                serverURL: serverURL,
                token: tok
            )
        }
        .onOpenURL { incoming in
            guard incoming.scheme?.lowercased() == "videofinder",
                  incoming.host?.lowercased() == "enqueue",
                  let comps = URLComponents(url: incoming, resolvingAgainstBaseURL: false),
                  let rawURL = comps.queryItems?.first(where: { $0.name == "url" })?.value,
                  !rawURL.isEmpty else {
                return
            }
            let priority = comps.queryItems?.first(where: { $0.name == "priority" })?.value == "later" ? "later" : "now"
            let manual = manualFinderToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let tok = manual.isEmpty ? store.capturedFinderToken : manual
            offlineManager.enqueueSharedURLFromExtension(
                rawURL: rawURL,
                priority: priority,
                serverURL: serverURL,
                token: tok
            )
        }
        .sheet(isPresented: $store.showSettings) {
            SettingsSheet(
                serverURL: $serverURL,
                matchFirefoxUA: $matchFirefoxUA,
                useNativePlayer: $useNativePlayer,
                requireBiometricLock: $requireBiometricLock,
                uploadPhotoPath: $uploadPhotoPath,
                uploadVideoPath: $uploadVideoPath,
                manualFinderToken: $manualFinderToken,
                store: store,
                offlineManager: offlineManager,
                uploadManager: uploadManager,
                onPlayOffline: { item in
                    nativePlayer.open(offlineManager.makeNativeRequest(for: item))
                }
            )
        }
        .sheet(isPresented: $showOfflineSheetFromError) {
            OfflineVideosSheet(offlineManager: offlineManager) { item in
                nativePlayer.open(offlineManager.makeNativeRequest(for: item))
            }
        }
        .fullScreenCover(item: $store.inAppBrowserItem) { item in
            InAppBrowserSheet(
                initialURL: item.url,
                matchFirefoxUA: matchFirefoxUA,
                onClose: {
                    store.inAppBrowserItem = nil
                },
                onScanInImporter: { url, title, html in
                    store.inAppBrowserItem = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        store.handoffPageToImporter(url: url, title: title, html: html)
                    }
                }
            )
        }
    }

    private func enqueuePickedFilesForBackgroundUpload(_ files: [PickedMediaFile], endpointOverride: String?) {
        guard !files.isEmpty else { return }
        let token = effectiveFinderToken
        let photoPath = uploadPhotoPath
        let videoPath = uploadVideoPath
        let targetServer = serverURL

        let finishEnqueue: (String?) -> Void = { cookieHeader in
            for file in files {
                uploadManager.enqueuePickedFile(
                    file,
                    serverURL: targetServer,
                    endpointOverride: endpointOverride,
                    photoPath: photoPath,
                    videoPath: videoPath,
                    finderToken: token,
                    cookieHeader: cookieHeader
                )
            }
        }

        if let normalized = store.normalizeURL(targetServer) {
            store.fetchCookieHeader(for: normalized, completion: finishEnqueue)
        } else {
            finishEnqueue(nil)
        }
    }
}

private struct AutoOfflinePackSettingsSection: View {
    let serverURL: String
    let token: String
    @ObservedObject var offlineManager: OfflineVideoManager

    @AppStorage("vfAutoOfflineEnabled") private var enabled = false
    @AppStorage("vfAutoOfflineSource") private var source = "favourites"
    @AppStorage("vfAutoOfflineMaxCount") private var maxCount = 5
    @AppStorage("vfAutoOfflineMaxGB") private var maxGB = 3.0

    var body: some View {
        Section {
            Toggle("Enable Smart Auto-Offline Pack", isOn: $enabled)

            Picker("Pack Source", selection: $source) {
                Text("Latest Favourites").tag("favourites")
                Text("Recent Local Videos").tag("unwatched")
            }

            Stepper("Max Videos: \(maxCount)", value: $maxCount, in: 3...20)
            Stepper("Storage Cap: \(Int(maxGB)) GB", value: $maxGB, in: 1...15, step: 1)

            Button {
                offlineManager.syncAutoOfflinePack(
                    serverURL: serverURL,
                    token: token,
                    source: source,
                    maxCount: maxCount,
                    maxGB: maxGB
                )
            } label: {
                HStack {
                    Label(offlineManager.isSyncingAutoPack ? "Syncing Pack..." : "Sync Auto-Offline Pack Now", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if offlineManager.isSyncingAutoPack {
                        ProgressView()
                    }
                }
            }
            .disabled(offlineManager.isSyncingAutoPack)
        } header: {
            Text("Smart Auto-Offline Packs")
        } footer: {
            Text("Automatically caches your selected pack up to the GB cap and evicts oldest offline copies when over budget.")
        }
    }
}

private struct AutoOfflinePackSettingsSection: View {
    let serverURL: String
    let token: String
    @ObservedObject var offlineManager: OfflineVideoManager

    @AppStorage("vfAutoOfflineEnabled") private var enabled = false
    @AppStorage("vfAutoOfflineSource") private var source = "favourites"
    @AppStorage("vfAutoOfflineMaxCount") private var maxCount = 5
    @AppStorage("vfAutoOfflineMaxGB") private var maxGB = 3.0

    var body: some View {
        Section {
            Toggle("Enable Smart Auto-Offline Pack", isOn: $enabled)

            Picker("Pack Source", selection: $source) {
                Text("Latest Favourites").tag("favourites")
                Text("Recent Local Videos").tag("unwatched")
            }

            Stepper("Max Videos: \(maxCount)", value: $maxCount, in: 3...20)
            Stepper("Storage Cap: \(Int(maxGB)) GB", value: $maxGB, in: 1...15, step: 1)

            Button {
                offlineManager.syncAutoOfflinePack(
                    serverURL: serverURL,
                    token: token,
                    source: source,
                    maxCount: maxCount,
                    maxGB: maxGB
                )
            } label: {
                HStack {
                    Label(offlineManager.isSyncingAutoPack ? "Syncing Pack..." : "Sync Auto-Offline Pack Now", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if offlineManager.isSyncingAutoPack {
                        ProgressView()
                    }
                }
            }
            .disabled(offlineManager.isSyncingAutoPack)
        } header: {
            Text("Smart Auto-Offline Packs")
        } footer: {
            Text("Automatically caches your selected pack up to the GB cap and evicts oldest offline copies when over budget.")
        }
    }
}

struct SettingsSheet: View {
    @Binding var serverURL: String
    @Binding var matchFirefoxUA: Bool
    @Binding var useNativePlayer: Bool
    @Binding var requireBiometricLock: Bool
    @Binding var uploadPhotoPath: String
    @Binding var uploadVideoPath: String
    @Binding var manualFinderToken: String

    @ObservedObject var store: WebViewStore
    @ObservedObject var offlineManager: OfflineVideoManager
    @ObservedObject var uploadManager: BackgroundUploadManager
    let onPlayOffline: (OfflineVideoItem) -> Void

    @Environment(\.dismiss) private var dismiss

    @State private var draftURL: String = ""
    @State private var statusNote: String?
    @State private var pickedItems: [PhotosPickerItem] = []
    @State private var isStagingUploads = false

    private var effectiveFinderToken: String {
        let manual = manualFinderToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return manual.isEmpty ? store.capturedFinderToken : manual
    }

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

                LoadingAnimationSettingsSection()

                Section {
                    NavigationLink {
                        OfflineVideosListView(offlineManager: offlineManager) { item in
                            dismiss()
                            onPlayOffline(item)
                        }
                    } label: {
                        HStack {
                            Label("Offline Videos", systemImage: "arrow.down.circle")
                            Spacer()
                            Text(
                                offlineManager.items.isEmpty
                                    ? "Empty"
                                    : "\(offlineManager.items.count) · \(Formatters.byteCount(offlineManager.totalStorageBytes))"
                            )
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Offline Cache")
                } footer: {
                    Text("Saved videos stay on your iPhone in Documents/OfflineVideos/ and play even when Tailscale or your Windows server is unreachable.")
                }

                AutoOfflinePackSettingsSection(
                    serverURL: serverURL,
                    token: effectiveFinderToken,
                    offlineManager: offlineManager
                )

                AutoOfflinePackSettingsSection(
                    serverURL: serverURL,
                    token: effectiveFinderToken,
                    offlineManager: offlineManager
                )

                Section {
                    PhotosPicker(
                        selection: $pickedItems,
                        maxSelectionCount: 25,
                        matching: .any(of: [.images, .videos]),
                        photoLibrary: .shared()
                    ) {
                        HStack {
                            Label(
                                isStagingUploads ? "Preparing media…" : "Upload Photos & Videos in Background",
                                systemImage: "icloud.and.arrow.up"
                            )
                            if isStagingUploads {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isStagingUploads)

                    if !uploadManager.items.isEmpty {
                        ForEach(uploadManager.items) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    Image(systemName: statusIcon(for: item.status))
                                        .foregroundStyle(statusColor(for: item.status))
                                    Text(item.filename)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Spacer()
                                    if item.status == .failed {
                                        Button("Retry") {
                                            retryUpload(item)
                                        }
                                        .font(.caption.weight(.semibold))
                                        .buttonStyle(.bordered)
                                    } else if item.status == .queued || item.status == .uploading {
                                        Button {
                                            uploadManager.cancel(item)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }

                                if item.status == .uploading || item.status == .queued {
                                    ProgressView(value: item.progress)
                                }

                                Text(item.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }

                        if uploadManager.items.contains(where: { $0.status != .queued && $0.status != .uploading }) {
                            Button("Clear Finished Uploads") {
                                uploadManager.clearFinished()
                            }
                            .font(.footnote)
                        }
                    }

                    DisclosureGroup("Upload Endpoints & Token") {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Photo Upload Path")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("/api/posts/upload", text: $uploadPhotoPath)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote.monospaced())
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Video Upload Path")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField("/api/videos/upload", text: $uploadVideoPath)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote.monospaced())
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(
                                store.capturedFinderToken.isEmpty
                                    ? "X-Finder-Token (Auto-captured when browsing, or enter manually)"
                                    : "X-Finder-Token (Auto-captured ✓ — override optional)"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            SecureField("Optional manual token override", text: $manualFinderToken)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.footnote.monospaced())
                        }
                    }
                } header: {
                    Text("Background Uploads")
                } footer: {
                    Text("Uses an iOS background URLSession so uploads continue reliably even if you lock your screen or switch apps.")
                }

                Section {
                    Toggle("Require Face ID on Open", isOn: $requireBiometricLock)
                } header: {
                    Text("Privacy & Security")
                } footer: {
                    Text("The screen always blurs automatically in the iOS App Switcher. Enable Face ID lock if you also want an in-app biometric prompt when reopening VF Client.")
                }

                Section {
                    Toggle("Use Native Video Player", isOn: $useNativePlayer)
                    Toggle("Pause Windows Archive Sync", isOn: $matchFirefoxUA)
                } header: {
                    Text("Playback & Behavior")
                } footer: {
                    Text("Native player uses AVPlayer with double-tap seek, playback speeds, offline saving, and Picture-in-Picture. Archive sync pause appends FxiOS to the User-Agent (restart app to apply).")
                }

                Section("Web Storage") {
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
            .onChange(of: pickedItems) { newItems in
                guard !newItems.isEmpty else { return }
                handlePickedItems(newItems)
            }
        }
    }

    private func handlePickedItems(_ selection: [PhotosPickerItem]) {
        isStagingUploads = true
        pickedItems = []

        let targetServer = serverURL
        let token = effectiveFinderToken
        let photoPath = uploadPhotoPath
        let videoPath = uploadVideoPath

        Task {
            var stagedFiles: [PickedMediaFile] = []
            for item in selection {
                if let file = try? await item.loadTransferable(type: PickedMediaFile.self) {
                    stagedFiles.append(file)
                }
            }

            await MainActor.run {
                isStagingUploads = false
                guard !stagedFiles.isEmpty else {
                    statusNote = "Could not load selected media for upload."
                    return
                }

                let finishEnqueue: (String?) -> Void = { cookieHeader in
                    for file in stagedFiles {
                        uploadManager.enqueuePickedFile(
                            file,
                            serverURL: targetServer,
                            photoPath: photoPath,
                            videoPath: videoPath,
                            finderToken: token,
                            cookieHeader: cookieHeader
                        )
                    }
                    statusNote = "Queued \(stagedFiles.count) file\(stagedFiles.count == 1 ? "" : "s") for background upload."
                }

                if let normalized = store.normalizeURL(targetServer) {
                    store.fetchCookieHeader(for: normalized, completion: finishEnqueue)
                } else {
                    finishEnqueue(nil)
                }
            }
        }
    }

    private func retryUpload(_ item: BackgroundUploadItem) {
        let token = effectiveFinderToken
        if let url = URL(string: item.endpointURL) {
            store.fetchCookieHeader(for: url) { cookieHeader in
                uploadManager.retry(item, finderToken: token, cookieHeader: cookieHeader)
            }
        } else {
            uploadManager.retry(item, finderToken: token, cookieHeader: nil)
        }
    }

    private func statusIcon(for status: UploadStatus) -> String {
        switch status {
        case .queued: return "clock.fill"
        case .uploading: return "arrow.up.circle.fill"
        case .completed: return "checkmark.circle.fill"
        case .duplicate: return "doc.on.doc.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private func statusColor(for status: UploadStatus) -> Color {
        switch status {
        case .queued: return .secondary
        case .uploading: return .blue
        case .completed: return .green
        case .duplicate: return .orange
        case .failed: return .red
        }
    }
}
