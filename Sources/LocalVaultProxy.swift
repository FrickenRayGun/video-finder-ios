import Foundation
import Network

final class LocalVaultProxy: ObservableObject {
    static let shared = LocalVaultProxy()

    @Published private(set) var port: UInt16 = 0
    @Published private(set) var isRunning: Bool = false
    @Published private(set) var metadataRefreshCounter: Int = 0

    private var listener: NWListener?
    private var listenerReady: Bool = false
    private var listenerStarting: Bool = false
    private let queue = DispatchQueue(label: "com.frickenraygun.videofinder.vaultproxy", qos: .userInitiated)
    private let connQueue = DispatchQueue(label: "com.frickenraygun.videofinder.vaultproxy.conn", qos: .userInitiated, attributes: .concurrent)
    private let manifestLock = NSLock()
    private let cacheDir: URL

    private final class ActiveRequestBox {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        private var cancelled = false

        func set(_ task: Task<Void, Never>) {
            lock.lock()
            let alreadyCancelled = cancelled
            if !alreadyCancelled { self.task = task }
            lock.unlock()
            if alreadyCancelled { task.cancel() }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let t = task
            task = nil
            lock.unlock()
            t?.cancel()
        }
    }

    private struct ManifestPayload: Decodable {
        struct Entry: Decodable {
            let cloudRelPath: String
            let thumbRelPath: String?
            let thumbSize: Int?
            let size: Int64?
            let mimeType: String?
        }
        struct PostEntry: Decodable {
            let cloudRelPath: String?
            let thumbRelPath: String?
            let viewRelPath: String?
            let mimeType: String?
        }
        let videos: [String: Entry]
        let avatars: [String: String]?
        let posts: [String: PostEntry]?
    }

    private let preferredPorts: [UInt16] = [18766, 18767, 18768]
    private var manifestCache: ManifestPayload?
    private var metadataSyncTask: (id: UUID, task: Task<Void, Error>)?
    private var lastMetadataSyncAt: Date = .distantPast
    private var cachedPatchedHtml: (data: Data, etag: String)?
    private var cachedCatalog: (data: Data, etag: String, revision: String)?
    private var inFlightMedia: [String: (id: UUID, task: Task<Data, Error>)] = [:]
    private var activeMediaFetches: Int = 0
    private var mediaFetchWaiters: [CheckedContinuation<Void, Never>] = []

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.cacheDir = caches.appendingPathComponent("vf_vault_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    var baseURLString: String? {
        guard isRunning, port > 0 else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    var hasCachedMetadata: Bool {
        let fm = FileManager.default
        return ["Video Finder.html", "catalog.json", "manifest.json"].allSatisfy {
            fm.fileExists(atPath: cacheDir.appendingPathComponent($0).path)
        }
    }

    func cachedMetadataSummary() -> (videoCount: Int, postCount: Int, updatedAt: Date?) {
        let fm = FileManager.default
        let mURL = cacheDir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: mURL),
              let decoded = try? JSONDecoder().decode(ManifestPayload.self, from: data) else {
            return (0, 0, nil)
        }
        let attrs = try? fm.attributesOfItem(atPath: mURL.path)
        let modDate = attrs?[.modificationDate] as? Date
        return (decoded.videos.count, decoded.posts?.count ?? 0, modDate)
    }

    func start() {
        queue.async { [weak self] in
            guard let self = self, self.listener == nil else { return }
            self.startListener(portIndex: 0)
        }
    }

    func ensureRunning() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.listener != nil && (self.listenerReady || self.listenerStarting) {
                return
            }
            if let stale = self.listener {
                self.listener = nil
                self.listenerReady = false
                self.listenerStarting = false
                stale.cancel()
            }
            self.startListener(portIndex: 0)
        }
    }

    private func startListener(portIndex: Int) {
        let endpointPort: NWEndpoint.Port = portIndex < preferredPorts.count
            ? (NWEndpoint.Port(rawValue: preferredPorts[portIndex]) ?? .any)
            : .any
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: endpointPort)
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    let p = l.port?.rawValue ?? 0
                    self.listenerStarting = false
                    self.listenerReady = p > 0
                    DispatchQueue.main.async {
                        self.port = p
                        self.isRunning = p > 0
                    }
                case .waiting:
                    if self.listener === l {
                        self.listenerStarting = false
                        self.listenerReady = false
                    }
                case .failed:
                    guard self.listener === l else { return }
                    self.listener = nil
                    self.listenerStarting = false
                    self.listenerReady = false
                    l.cancel()
                    if portIndex < self.preferredPorts.count {
                        self.startListener(portIndex: portIndex + 1)
                    } else {
                        DispatchQueue.main.async {
                            self.isRunning = false
                            self.port = 0
                        }
                    }
                case .cancelled:
                    if self.listener === l {
                        self.listener = nil
                        self.listenerStarting = false
                        self.listenerReady = false
                        DispatchQueue.main.async {
                            self.isRunning = false
                            self.port = 0
                        }
                    }
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in self?.handleConnection(conn) }
            self.listener = l
            self.listenerStarting = true
            self.listenerReady = false
            l.start(queue: self.queue)
        } catch {
            if portIndex < preferredPorts.count {
                startListener(portIndex: portIndex + 1)
            } else {
                self.listener = nil
                self.listenerStarting = false
                self.listenerReady = false
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.port = 0
                }
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.listener?.cancel()
            self.listener = nil
            self.listenerStarting = false
            self.listenerReady = false
            DispatchQueue.main.async {
                self.isRunning = false
                self.port = 0
            }
        }
    }

    func refreshMetadataCache() async throws {
        manifestLock.lock()
        if let existing = metadataSyncTask {
            manifestLock.unlock()
            try await existing.task.value
            return
        }
        let syncID = UUID()
        let syncTask = Task<Void, Error> { [weak self] in
            guard let self = self else { throw URLError(.cancelled) }
            defer {
                self.manifestLock.lock()
                if self.metadataSyncTask?.id == syncID {
                    self.metadataSyncTask = nil
                }
                self.manifestLock.unlock()
            }
            let vault = CryptomatorVault.shared
            let drive = DriveAuthManager.shared
            vault.invalidateFileCachePrefix(".vf-mobile")

            let fetchAndSave: (String) async throws -> Void = { [self] name in
                let df = try await vault.resolveEncryptedFile(logicalRelPath: ".vf-mobile/\(name)", drive: drive)
                let plain = try await vault.decryptFullFile(driveFile: df, drive: drive)
                let dst = self.cacheDir.appendingPathComponent(name)
                try plain.write(to: dst, options: .atomic)
                if name == "manifest.json" {
                    let decoded = try? JSONDecoder().decode(ManifestPayload.self, from: plain)
                    self.manifestLock.lock()
                    self.manifestCache = decoded
                    self.manifestLock.unlock()
                }
            }

            try await fetchAndSave("manifest.json")
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await fetchAndSave("Video Finder.html") }
                group.addTask { try await fetchAndSave("catalog.json") }
                group.addTask { try? await fetchAndSave("bookmarks.json") }
                group.addTask { try? await fetchAndSave("posts.json") }
                try await group.waitForAll()
            }
            self.manifestLock.lock()
            self.lastMetadataSyncAt = Date()
            self.cachedPatchedHtml = nil
            self.cachedCatalog = nil
            self.manifestLock.unlock()
            DispatchQueue.main.async {
                self.metadataRefreshCounter += 1
            }
        }
        metadataSyncTask = (syncID, syncTask)
        manifestLock.unlock()
        try await syncTask.value
    }

    private func getManifestEntry(for id: String) async throws -> ManifestPayload.Entry? {
        manifestLock.lock()
        let cached = manifestCache
        manifestLock.unlock()
        if let cached = cached {
            return cached.videos[id]
        }
        let mData = try await loadOrFetchCached(name: "manifest.json")
        let decoded = try JSONDecoder().decode(ManifestPayload.self, from: mData)
        manifestLock.lock()
        manifestCache = decoded
        manifestLock.unlock()
        return decoded.videos[id]
    }

    func resolveVaultVideo(for id: String) async throws -> (driveFile: DriveAuthManager.DriveFile, totalPlainSize: Int64) {
        guard let entry = try await getManifestEntry(for: id) else {
            throw NSError(domain: "LocalVaultProxy", code: 404, userInfo: [NSLocalizedDescriptionKey: "Video missing in Drive Vault manifest."])
        }
        let driveFile = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: entry.cloudRelPath)
        let totalPlain = try CryptomatorVault.shared.plaintextSize(for: driveFile)
        return (driveFile, totalPlain)
    }

    func invalidateVaultVideo(for id: String) async {
        if let entry = try? await getManifestEntry(for: id) {
            CryptomatorVault.shared.invalidateFile(logicalRelPath: entry.cloudRelPath)
        }
    }

    func prewarmVaultVideo(url: URL) {
        let path = url.path
        var videoID: String?
        for prefix in ["/video-low/", "/video-short/", "/stream/", "/video/"] {
            if path.hasPrefix(prefix) {
                let raw = String(path.dropFirst(prefix.count))
                let decoded = raw.removingPercentEncoding ?? raw
                if !decoded.isEmpty { videoID = decoded }
                break
            }
        }
        guard let id = videoID else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            if let (driveFile, _) = try? await self.resolveVaultVideo(for: id) {
                await CryptomatorVault.shared.prewarmHeaderAndHead(driveFile: driveFile)
            }
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        let box = ActiveRequestBox()
        conn.stateUpdateHandler = { state in
            switch state {
            case .failed, .cancelled:
                box.cancel()
            default:
                break
            }
        }
        conn.start(queue: connQueue)
        receiveRequestHeader(conn: conn, buffer: Data(), box: box)
    }

    private func receiveRequestHeader(conn: NWConnection, buffer: Data, box: ActiveRequestBox) {
        let headerTerminator = Data("\r\n\r\n".utf8)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self = self, error == nil else {
                box.cancel()
                conn.cancel()
                return
            }
            var acc = buffer
            if let data = data, !data.isEmpty {
                acc.append(data)
            }
            if let headerRange = acc.range(of: headerTerminator) {
                let headerSlice = acc[..<headerRange.lowerBound]
                var contentLength = 0
                if let headerText = String(data: headerSlice, encoding: .utf8) {
                    for line in headerText.components(separatedBy: "\r\n") {
                        let lower = line.lowercased()
                        if lower.hasPrefix("content-length:") {
                            contentLength = Int(lower.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                            break
                        }
                    }
                }
                if contentLength > 0 && contentLength <= 65536 && acc.count < headerRange.upperBound + contentLength && !isComplete {
                    self.receiveRequestHeader(conn: conn, buffer: acc, box: box)
                    return
                }
                guard !acc.isEmpty, let rawReq = String(data: acc[..<headerRange.upperBound], encoding: .utf8) else {
                    conn.cancel()
                    return
                }
                let task: Task<Void, Never> = Task { [weak self] in
                    guard let self else {
                        conn.cancel()
                        return
                    }
                    await self.routeRequest(rawReq: rawReq, conn: conn)
                }
                box.set(task)
            } else if isComplete || acc.count >= 32768 {
                guard !acc.isEmpty, let rawReq = String(data: acc, encoding: .utf8) else {
                    conn.cancel()
                    return
                }
                let task: Task<Void, Never> = Task { [weak self] in
                    guard let self else {
                        conn.cancel()
                        return
                    }
                    await self.routeRequest(rawReq: rawReq, conn: conn)
                }
                box.set(task)
            } else {
                self.receiveRequestHeader(conn: conn, buffer: acc, box: box)
            }
        }
    }

    private func routeRequest(rawReq: String, conn: NWConnection) async {
        let lines = rawReq.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let targetParts = target.split(separator: "?", maxSplits: 1)
        let pathOnly = String(targetParts[0])
        let queryOnly = targetParts.count > 1 ? String(targetParts[1]) : ""

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        do {
            if pathOnly == "/health" {
                let body = Data("video-finder-vault".utf8)
                sendHTTP(conn: conn, status: "200 OK", contentType: "text/plain; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count)
                return
            }
            if pathOnly == "/" || pathOnly == "/index.html" {
                let (patched, etag) = try await loadPatchedHtmlWithETag()
                if matchesIfNoneMatch(headers["if-none-match"], etag: etag) {
                    sendHTTP(conn: conn, status: "304 Not Modified", contentType: "text/html; charset=utf-8", body: Data(), contentLengthOverride: 0, extraHeaders: ["ETag": "\"\(etag)\"", "Cache-Control": "private, no-cache"])
                    return
                }
                sendHTTP(conn: conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: method == "HEAD" ? Data() : patched, contentLengthOverride: patched.count, extraHeaders: ["ETag": "\"\(etag)\"", "Cache-Control": "private, no-cache"])
                return
            }
            if pathOnly == "/api/state" || pathOnly == "/catalog" {
                let (cat, etag, catRev) = try await loadCatalogWithETag()
                if let qRev = queryParam("revision", in: queryOnly), !qRev.isEmpty, (qRev == etag || (!catRev.isEmpty && qRev == catRev)) {
                    sendHTTP(conn: conn, status: "204 No Content", contentType: "application/json; charset=utf-8", body: Data(), contentLengthOverride: 0, extraHeaders: ["ETag": "\"\(etag)\"", "Cache-Control": "private, no-cache"])
                    return
                }
                if matchesIfNoneMatch(headers["if-none-match"], etag: etag) {
                    sendHTTP(conn: conn, status: "304 Not Modified", contentType: "application/json; charset=utf-8", body: Data(), contentLengthOverride: 0, extraHeaders: ["ETag": "\"\(etag)\"", "Cache-Control": "private, no-cache"])
                    return
                }
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : cat, contentLengthOverride: cat.count, extraHeaders: ["ETag": "\"\(etag)\"", "Cache-Control": "private, no-cache"])
                return
            }
            if pathOnly == "/api/posts" {
                let body = await loadOptionalCached(name: "posts.json") ?? Data("[]".utf8)
                let rev = quickETag(prefix: "posts", data: body)
                if let qRev = queryParam("revision", in: queryOnly), !qRev.isEmpty, qRev == rev {
                    sendHTTP(conn: conn, status: "204 No Content", contentType: "application/json; charset=utf-8", body: Data(), contentLengthOverride: 0, extraHeaders: ["X-Finder-Posts-Revision": rev, "Cache-Control": "private, no-cache"])
                    return
                }
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count, extraHeaders: ["X-Finder-Posts-Revision": rev, "Cache-Control": "private, no-cache"])
                return
            }
            if pathOnly == "/api/bookmarks" {
                let fallback = Data("{\"revision\":\"vault-readonly\",\"entries\":[],\"folders\":[],\"readOnly\":true}".utf8)
                let body = await loadOptionalCached(name: "bookmarks.json") ?? fallback
                let rev = quickETag(prefix: "bm", data: body)
                let jsonRev = ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["revision"] as? String) ?? ""
                if let qRev = queryParam("revision", in: queryOnly), !qRev.isEmpty, (qRev == rev || (!jsonRev.isEmpty && qRev == jsonRev)) {
                    sendHTTP(conn: conn, status: "204 No Content", contentType: "application/json; charset=utf-8", body: Data(), contentLengthOverride: 0, extraHeaders: ["ETag": "\"\(rev)\"", "Cache-Control": "private, no-cache"])
                    return
                }
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count, extraHeaders: ["ETag": "\"\(rev)\"", "Cache-Control": "private, no-cache"])
                return
            }
            if pathOnly == "/api/prefs" {
                let body = Data("{\"readOnly\":true}".utf8)
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count)
                return
            }
            if pathOnly == "/api/ai/search" {
                let body = Data("{\"results\":[],\"matchedProfiles\":[],\"readOnly\":true}".utf8)
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count)
                return
            }
            if pathOnly == "/api/visual/similar" {
                let body = Data("{\"results\":[],\"readOnly\":true}".utf8)
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count)
                return
            }
            if pathOnly == "/api/importer/status" || pathOnly == "/api/torrents/status" || pathOnly == "/api/archive/status" || pathOnly == "/api/ai/status" || pathOnly == "/api/duplicates/status" || pathOnly == "/api/bookmarks/link-check" || pathOnly == "/api/bookmarks/download" || pathOnly == "/api/visual/status" || pathOnly == "/api/hygiene/status" {
                let body = Data("{\"readOnly\":true,\"active\":[],\"queued\":[],\"history\":[],\"running\":false,\"revision\":\"vault-readonly\"}".utf8)
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count)
                return
            }
            if pathOnly == "/api/net-probe" {
                let body = Data(repeating: 0, count: 16384)
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/octet-stream", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count, extraHeaders: ["Cache-Control": "no-store"])
                return
            }
            if pathOnly == "/favicon.ico" {
                sendHTTP(conn: conn, status: "204 No Content", contentType: "image/x-icon", body: Data(), contentLengthOverride: 0)
                return
            }
            if pathOnly == "/api/bookmark-session" {
                let body = Data("{\"token\":\"vault-readonly\",\"readOnly\":true}".utf8)
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count)
                return
            }
            if pathOnly == "/api/shorts/prewarm" || pathOnly == "/api/metadata" {
                let body = Data("{\"ok\":true,\"readOnly\":true}".utf8)
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : body, contentLengthOverride: body.count)
                return
            }
            if pathOnly.hasPrefix("/avatar/") {
                let rawKey = Self.stripImageExtension(String(pathOnly.dropFirst("/avatar/".count)))
                let key = rawKey.removingPercentEncoding ?? rawKey
                let avatarData = try await fetchOrDecryptAvatar(key: key)
                let avETag = "av-\(key)-\(avatarData.count)"
                if matchesIfNoneMatch(headers["if-none-match"], etag: avETag) {
                    sendHTTP(conn: conn, status: "304 Not Modified", contentType: "image/jpeg", body: Data(), contentLengthOverride: 0, extraHeaders: ["ETag": "\"\(avETag)\"", "Cache-Control": "private, max-age=86400"])
                    return
                }
                sendHTTP(conn: conn, status: "200 OK", contentType: "image/jpeg", body: method == "HEAD" ? Data() : avatarData, contentLengthOverride: avatarData.count, extraHeaders: ["ETag": "\"\(avETag)\"", "Cache-Control": "private, max-age=86400"])
                return
            }
            if pathOnly.hasPrefix("/post-thumb/") || pathOnly.hasPrefix("/post-view/") || pathOnly.hasPrefix("/post-image/") {
                let kind: String
                let prefixLen: Int
                if pathOnly.hasPrefix("/post-thumb/") {
                    kind = "thumb"; prefixLen = "/post-thumb/".count
                } else if pathOnly.hasPrefix("/post-view/") {
                    kind = "view"; prefixLen = "/post-view/".count
                } else {
                    kind = "image"; prefixLen = "/post-image/".count
                }
                let rawId = Self.stripImageExtension(String(pathOnly.dropFirst(prefixLen)))
                let id = rawId.removingPercentEncoding ?? rawId
                let (postData, mime) = try await fetchOrDecryptPostMedia(id: id, kind: kind)
                let pETag = "pm-\(kind)-\(id)-\(postData.count)"
                if matchesIfNoneMatch(headers["if-none-match"], etag: pETag) {
                    sendHTTP(conn: conn, status: "304 Not Modified", contentType: mime, body: Data(), contentLengthOverride: 0, extraHeaders: ["ETag": "\"\(pETag)\"", "Cache-Control": "private, max-age=86400"])
                    return
                }
                sendHTTP(conn: conn, status: "200 OK", contentType: mime, body: method == "HEAD" ? Data() : postData, contentLengthOverride: postData.count, extraHeaders: ["ETag": "\"\(pETag)\"", "Cache-Control": "private, max-age=86400"])
                return
            }
            if pathOnly.hasPrefix("/thumb/") {
                if queryOnly.contains("sprite=") {
                    sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Sprites unavailable in Drive Vault mode\"}".utf8))
                    return
                }
                let rawId = Self.stripImageExtension(String(pathOnly.dropFirst("/thumb/".count)))
                let id = rawId.removingPercentEncoding ?? rawId
                let (thumbData, thumbMime) = try await fetchOrDecryptThumb(id: id)
                let thumbETag = "t-\(id)-\(thumbData.count)"
                if matchesIfNoneMatch(headers["if-none-match"], etag: thumbETag) {
                    sendHTTP(conn: conn, status: "304 Not Modified", contentType: thumbMime, body: Data(), contentLengthOverride: 0, extraHeaders: ["ETag": "\"\(thumbETag)\"", "Cache-Control": "private, max-age=86400"])
                    return
                }
                sendHTTP(conn: conn, status: "200 OK", contentType: thumbMime, body: method == "HEAD" ? Data() : thumbData, contentLengthOverride: thumbData.count, extraHeaders: ["ETag": "\"\(thumbETag)\"", "Cache-Control": "private, max-age=86400"])
                return
            }
            if pathOnly.hasPrefix("/video/") || pathOnly.hasPrefix("/video-low/") || pathOnly.hasPrefix("/video-short/") || pathOnly.hasPrefix("/stream/") {
                let prefix: String
                if pathOnly.hasPrefix("/video-low/") { prefix = "/video-low/" }
                else if pathOnly.hasPrefix("/video-short/") { prefix = "/video-short/" }
                else if pathOnly.hasPrefix("/stream/") { prefix = "/stream/" }
                else { prefix = "/video/" }
                let rawId = String(pathOnly.dropFirst(prefix.count))
                let id = rawId.removingPercentEncoding ?? rawId
                try await serveEncryptedVideo(id: id, method: method, rangeHeader: headers["range"], conn: conn)
                return
            }
            sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Read-only Drive Vault mode\"}".utf8))
        } catch {
            let nsErr = error as NSError
            let statusLine = nsErr.code == 404 ? "404 Not Found" : "503 Service Unavailable"
            let errObj = (try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription])) ?? Data("{\"error\":\"Drive Vault error\"}".utf8)
            sendHTTP(conn: conn, status: statusLine, contentType: "application/json", body: errObj)
        }
    }

    private func queryParam(_ name: String, in query: String) -> String? {
        guard !query.isEmpty else { return nil }
        for part in query.split(separator: "&") {
            let kv = part.split(separator: "=", maxSplits: 1)
            if kv.first == Substring(name) {
                let raw = kv.count > 1 ? String(kv[1]) : ""
                return raw.removingPercentEncoding ?? raw
            }
        }
        return nil
    }

    private func matchesIfNoneMatch(_ header: String?, etag: String) -> Bool {
        guard let header = header, !header.isEmpty, !etag.isEmpty else { return false }
        for part in header.split(separator: ",") {
            var token = part.trimmingCharacters(in: .whitespaces)
            if token == "*" { return true }
            if token.hasPrefix("W/") { token = String(token.dropFirst(2)) }
            token = token.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if token == etag { return true }
        }
        return false
    }

    private func quickETag(prefix: String, data: Data) -> String {
        let head = data.prefix(64).reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let tail = data.suffix(64).reduce(head) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return "\(prefix)-\(data.count)-\(String(tail, radix: 16))"
    }

    private func loadPatchedHtmlWithETag() async throws -> (Data, String) {
        manifestLock.lock()
        let hit = cachedPatchedHtml
        manifestLock.unlock()
        if let hit = hit {
            triggerBackgroundRefreshIfStale()
            return (hit.data, hit.etag)
        }
        let html = try await loadOrFetchCached(name: "Video Finder.html")
        let patched = Self.injectReadOnlyPhoneMeta(html)
        let etag = quickETag(prefix: "html", data: patched)
        manifestLock.lock()
        cachedPatchedHtml = (patched, etag)
        manifestLock.unlock()
        return (patched, etag)
    }

    private func loadCatalogWithETag() async throws -> (Data, String, String) {
        manifestLock.lock()
        let hit = cachedCatalog
        manifestLock.unlock()
        if let hit = hit {
            triggerBackgroundRefreshIfStale()
            return (hit.data, hit.etag, hit.revision)
        }
        let cat = try await loadOrFetchCached(name: "catalog.json")
        let etag = quickETag(prefix: "cat", data: cat)
        let rev = ((try? JSONSerialization.jsonObject(with: cat) as? [String: Any])?["revision"] as? String) ?? ""
        manifestLock.lock()
        cachedCatalog = (cat, etag, rev)
        manifestLock.unlock()
        return (cat, etag, rev)
    }

    private func triggerBackgroundRefreshIfStale() {
        manifestLock.lock()
        let age = Date().timeIntervalSince(lastMetadataSyncAt)
        manifestLock.unlock()
        if age > 300 {
            Task.detached(priority: .utility) {
                try? await LocalVaultProxy.shared.refreshMetadataCache()
            }
        }
    }

    private func loadOrFetchCached(name: String) async throws -> Data {
        let local = cacheDir.appendingPathComponent(name)
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            manifestLock.lock()
            let age = Date().timeIntervalSince(lastMetadataSyncAt)
            manifestLock.unlock()
            if age > 300 {
                Task.detached(priority: .utility) {
                    try? await LocalVaultProxy.shared.refreshMetadataCache()
                }
            }
            return existing
        }
        try await refreshMetadataCache()
        return try Data(contentsOf: local)
    }

    private func loadOptionalCached(name: String) async -> Data? {
        let local = cacheDir.appendingPathComponent(name)
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            triggerBackgroundRefreshIfStale()
            return existing
        }
        if let fetched = try? await decryptFullFileWithRetry(logicalRelPath: ".vf-mobile/\(name)"), !fetched.isEmpty {
            try? fetched.write(to: local, options: .atomic)
            return fetched
        }
        return nil
    }

    private static func stripImageExtension(_ raw: String) -> String {
        let lower = raw.lowercased()
        for ext in [".jpeg", ".jpg", ".webp", ".png", ".gif"] {
            if lower.hasSuffix(ext) {
                return String(raw.dropLast(ext.count))
            }
        }
        return raw
    }

    private static func imageMimeAndExt(for path: String) -> (mime: String, ext: String) {
        let lower = path.lowercased()
        if lower.hasSuffix(".webp") { return ("image/webp", ".webp") }
        if lower.hasSuffix(".png") { return ("image/png", ".png") }
        if lower.hasSuffix(".gif") { return ("image/gif", ".gif") }
        return ("image/jpeg", ".jpg")
    }

    private func acquireMediaSlot() async {
        manifestLock.lock()
        if activeMediaFetches < 6 {
            activeMediaFetches += 1
            manifestLock.unlock()
            return
        }
        manifestLock.unlock()
        await withCheckedContinuation { cont in
            manifestLock.lock()
            if activeMediaFetches < 6 {
                activeMediaFetches += 1
                manifestLock.unlock()
                cont.resume()
            } else {
                mediaFetchWaiters.append(cont)
                manifestLock.unlock()
            }
        }
    }

    private func releaseMediaSlot() {
        manifestLock.lock()
        if !mediaFetchWaiters.isEmpty {
            let next = mediaFetchWaiters.removeFirst()
            manifestLock.unlock()
            next.resume()
        } else {
            activeMediaFetches = max(0, activeMediaFetches - 1)
            manifestLock.unlock()
        }
    }

    private func decryptFullFileWithRetry(logicalRelPath: String) async throws -> Data {
        manifestLock.lock()
        if let existing = inFlightMedia[logicalRelPath] {
            manifestLock.unlock()
            return try await existing.task.value
        }
        let taskID = UUID()
        let task = Task<Data, Error> { [weak self] in
            guard let self = self else { throw URLError(.cancelled) }
            defer {
                self.manifestLock.lock()
                if self.inFlightMedia[logicalRelPath]?.id == taskID {
                    self.inFlightMedia.removeValue(forKey: logicalRelPath)
                }
                self.manifestLock.unlock()
            }
            await self.acquireMediaSlot()
            defer { self.releaseMediaSlot() }
            for attempt in 0..<2 {
                do {
                    let df = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: logicalRelPath)
                    return try await CryptomatorVault.shared.decryptFullFile(driveFile: df)
                } catch let err as NSError where attempt == 0 && (err.code == 404 || err.code == 416 || err.code == 502) {
                    CryptomatorVault.shared.invalidateFile(logicalRelPath: logicalRelPath)
                }
            }
            let df = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: logicalRelPath)
            return try await CryptomatorVault.shared.decryptFullFile(driveFile: df)
        }
        inFlightMedia[logicalRelPath] = (taskID, task)
        manifestLock.unlock()
        return try await task.value
    }

    private func fetchOrDecryptThumb(id: String) async throws -> (Data, String) {
        let thumbsDir = cacheDir.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
        let safeFile = id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        let entry = try? await getManifestEntry(for: id)
        let manifestThumbPath = entry?.thumbRelPath
        let relPath = (manifestThumbPath?.isEmpty == false) ? manifestThumbPath! : ".vf-mobile/thumbs/\(id).jpg"
        let (mime, ext) = Self.imageMimeAndExt(for: relPath)
        let tag = entry?.thumbSize.map { "_\($0)" } ?? ""
        let targetName = "\(safeFile)\(tag)\(ext)"
        let local = thumbsDir.appendingPathComponent(targetName)
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            return (existing, mime)
        }
        let plain = try await decryptFullFileWithRetry(logicalRelPath: relPath)
        if let oldFiles = try? FileManager.default.contentsOfDirectory(at: thumbsDir, includingPropertiesForKeys: nil) {
            for old in oldFiles {
                let n = old.lastPathComponent
                if n != targetName && (n.hasPrefix("\(safeFile)_") || n.hasPrefix("\(safeFile).")) {
                    try? FileManager.default.removeItem(at: old)
                }
            }
        }
        try plain.write(to: local, options: .atomic)
        return (plain, mime)
    }

    private func fetchOrDecryptAvatar(key: String) async throws -> Data {
        let avDir = cacheDir.appendingPathComponent("avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: avDir, withIntermediateDirectories: true)
        let safeKey = key.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        let local = avDir.appendingPathComponent("\(safeKey).jpg")
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            return existing
        }
        manifestLock.lock()
        let mAv = manifestCache?.avatars?[key]
        manifestLock.unlock()
        let relPath = (mAv?.isEmpty == false) ? mAv! : ".vf-mobile/avatars/\(key).jpg"
        let plain = try await decryptFullFileWithRetry(logicalRelPath: relPath)
        try plain.write(to: local, options: .atomic)
        return plain
    }

    private func fetchOrDecryptPostMedia(id: String, kind: String) async throws -> (Data, String) {
        let pmDir = cacheDir.appendingPathComponent("post_media", isDirectory: true)
        try? FileManager.default.createDirectory(at: pmDir, withIntermediateDirectories: true)
        let safeId = id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        manifestLock.lock()
        var postEntry = manifestCache?.posts?[id]
        manifestLock.unlock()
        if postEntry == nil {
            let mData = try await loadOrFetchCached(name: "manifest.json")
            if let decoded = try? JSONDecoder().decode(ManifestPayload.self, from: mData) {
                manifestLock.lock()
                manifestCache = decoded
                manifestLock.unlock()
                postEntry = decoded.posts?[id]
            }
        }
        guard let entry = postEntry else {
            throw NSError(domain: "LocalVaultProxy", code: 404, userInfo: [NSLocalizedDescriptionKey: "Post missing in Drive Vault manifest."])
        }
        let chosenPath: String?
        switch kind {
        case "thumb": chosenPath = [entry.thumbRelPath, entry.viewRelPath, entry.cloudRelPath].compactMap { $0 }.first { !$0.isEmpty }
        case "view": chosenPath = [entry.viewRelPath, entry.cloudRelPath, entry.thumbRelPath].compactMap { $0 }.first { !$0.isEmpty }
        default: chosenPath = [entry.cloudRelPath, entry.viewRelPath, entry.thumbRelPath].compactMap { $0 }.first { !$0.isEmpty }
        }
        guard let relPath = chosenPath, !relPath.isEmpty else {
            throw NSError(domain: "LocalVaultProxy", code: 404, userInfo: [NSLocalizedDescriptionKey: "Post media path missing."])
        }
        let (mime, ext) = Self.imageMimeAndExt(for: relPath)
        let local = pmDir.appendingPathComponent("\(kind)_\(safeId)\(ext)")
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            return (existing, mime)
        }
        let plain = try await decryptFullFileWithRetry(logicalRelPath: relPath)
        try plain.write(to: local, options: .atomic)
        return (plain, mime)
    }

    private func serveEncryptedVideo(id: String, method: String, rangeHeader: String?, conn: NWConnection) async throws {
        guard let entry = try await getManifestEntry(for: id) else {
            sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Video missing in vault manifest\"}".utf8))
            return
        }
        var driveFile = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: entry.cloudRelPath)
        var totalPlain: Int64
        do {
            totalPlain = try CryptomatorVault.shared.plaintextSize(for: driveFile)
        } catch {
            CryptomatorVault.shared.invalidateFile(logicalRelPath: entry.cloudRelPath)
            driveFile = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: entry.cloudRelPath)
            totalPlain = try CryptomatorVault.shared.plaintextSize(for: driveFile)
        }
        let mime = entry.mimeType ?? "video/mp4"

        if totalPlain <= 0 {
            sendHTTP(conn: conn, status: "200 OK", contentType: mime, body: Data(), contentLengthOverride: 0, extraHeaders: ["Accept-Ranges": "bytes"])
            return
        }

        if rangeHeader == nil {
            if method == "HEAD" {
                sendHTTP(
                    conn: conn,
                    status: "200 OK",
                    contentType: mime,
                    body: Data(),
                    contentLengthOverride: Int(min(Int64(Int.max), totalPlain)),
                    extraHeaders: ["Accept-Ranges": "bytes"]
                )
                return
            }
            for attempt in 0..<2 {
                do {
                    if totalPlain <= 0 {
                        sendHTTP(conn: conn, status: "200 OK", contentType: mime, body: Data(), contentLengthOverride: 0, extraHeaders: ["Accept-Ranges": "bytes"])
                        return
                    }
                    try await streamDecryptedRange(
                        conn: conn,
                        driveFile: driveFile,
                        mime: mime,
                        status: "200 OK",
                        range: 0...(totalPlain - 1),
                        totalPlain: totalPlain,
                        extraHeaders: ["Accept-Ranges": "bytes"]
                    )
                    return
                } catch let err as NSError where attempt == 0 && (err.code == 404 || err.code == 416 || err.code == 502) {
                    CryptomatorVault.shared.invalidateFile(logicalRelPath: entry.cloudRelPath)
                    driveFile = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: entry.cloudRelPath)
                    totalPlain = try CryptomatorVault.shared.plaintextSize(for: driveFile)
                }
            }
            return
        }

        var reqRange: ClosedRange<Int64>
        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
            let spec = rh.dropFirst(6).split(separator: ",").first ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            let firstPart = bounds.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let secondPart = bounds.count > 1 ? bounds[1].trimmingCharacters(in: .whitespaces) : ""
            if firstPart.isEmpty, let suffixLen = Int64(secondPart), suffixLen > 0 {
                let start = max(0, totalPlain - suffixLen)
                reqRange = start...(totalPlain - 1)
            } else if let start = Int64(firstPart), start >= 0 {
                if start >= totalPlain {
                    sendHTTP(
                        conn: conn,
                        status: "416 Range Not Satisfiable",
                        contentType: "text/plain",
                        body: Data(),
                        contentLengthOverride: 0,
                        extraHeaders: ["Content-Range": "bytes */\(totalPlain)"]
                    )
                    return
                }
                if !secondPart.isEmpty {
                    guard let end = Int64(secondPart), end >= start else {
                        sendHTTP(
                            conn: conn,
                            status: "416 Range Not Satisfiable",
                            contentType: "text/plain",
                            body: Data(),
                            contentLengthOverride: 0,
                            extraHeaders: ["Content-Range": "bytes */\(totalPlain)"]
                        )
                        return
                    }
                    reqRange = start...min(totalPlain - 1, end)
                } else {
                    // Open-ended range (bytes=start-): stream continuously in 2 MiB slices to EOF.
                    reqRange = start...(totalPlain - 1)
                }
            } else {
                sendHTTP(
                    conn: conn,
                    status: "416 Range Not Satisfiable",
                    contentType: "text/plain",
                    body: Data(),
                    contentLengthOverride: 0,
                    extraHeaders: ["Content-Range": "bytes */\(totalPlain)"]
                )
                return
            }
        } else {
            reqRange = 0...min(totalPlain - 1, 1024 * 1024 - 1)
        }

        var extra = [
            "Accept-Ranges": "bytes",
            "Content-Range": "bytes \(reqRange.lowerBound)-\(reqRange.upperBound)/\(totalPlain)",
        ]
        if method == "HEAD" {
            let len = Int(min(Int64(Int.max), reqRange.upperBound - reqRange.lowerBound + 1))
            sendHTTP(conn: conn, status: "206 Partial Content", contentType: mime, body: Data(), contentLengthOverride: len, extraHeaders: extra)
            return
        }
        for attempt in 0..<2 {
            do {
                try await streamDecryptedRange(
                    conn: conn,
                    driveFile: driveFile,
                    mime: mime,
                    status: "206 Partial Content",
                    range: reqRange,
                    totalPlain: totalPlain,
                    extraHeaders: extra
                )
                return
            } catch let err as NSError where attempt == 0 && (err.code == 404 || err.code == 416 || err.code == 502) {
                CryptomatorVault.shared.invalidateFile(logicalRelPath: entry.cloudRelPath)
                driveFile = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: entry.cloudRelPath)
                totalPlain = try CryptomatorVault.shared.plaintextSize(for: driveFile)
                if totalPlain <= 0 || reqRange.lowerBound >= totalPlain {
                    sendHTTP(
                        conn: conn,
                        status: "416 Range Not Satisfiable",
                        contentType: "text/plain",
                        body: Data(),
                        contentLengthOverride: 0,
                        extraHeaders: ["Content-Range": "bytes */\(max(0, totalPlain))"]
                    )
                    return
                }
                reqRange = reqRange.lowerBound...min(totalPlain - 1, reqRange.upperBound)
                extra["Content-Range"] = "bytes \(reqRange.lowerBound)-\(reqRange.upperBound)/\(totalPlain)"
            }
        }
    }

    private func streamDecryptedRange(
        conn: NWConnection,
        driveFile: DriveAuthManager.DriveFile,
        mime: String,
        status: String,
        range: ClosedRange<Int64>,
        totalPlain: Int64,
        extraHeaders: [String: String]
    ) async throws {
        let totalLen = range.upperBound - range.lowerBound + 1
        // Use a fast 512 KiB initial slice for rapid first-frame TTFB, then 2 MiB steady-state slices for fewer Drive RTTs.
        let firstSliceSize: Int64 = 512 * 1024
        let steadySliceSize: Int64 = 2 * 1024 * 1024

        // Fast path for single-slice ranges (<= 1 MiB): decrypt before sending headers so errors still return 503.
        if totalLen <= 1024 * 1024 {
            let (chunk, _, _) = try await CryptomatorVault.shared.decryptByteRange(
                driveFile: driveFile,
                requestedRange: range
            )
            sendHTTP(conn: conn, status: status, contentType: mime, body: chunk, contentLengthOverride: chunk.count, extraHeaders: extraHeaders)
            return
        }

        let firstEnd = min(range.upperBound, range.lowerBound + firstSliceSize - 1)
        let (firstChunk, _, _) = try await CryptomatorVault.shared.decryptByteRange(
            driveFile: driveFile,
            requestedRange: range.lowerBound...firstEnd
        )
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(mime)",
            "Content-Length: \(totalLen)",
            "Connection: close",
        ]
        for (k, v) in extraHeaders { headerLines.append("\(k): \(v)") }
        let headData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        guard await sendRaw(headData, on: conn, isFinal: false) else {
            conn.cancel()
            return
        }
        let firstIsFinal = firstEnd >= range.upperBound
        guard await sendRaw(firstChunk, on: conn, isFinal: firstIsFinal) else {
            conn.cancel()
            return
        }
        var cursor = firstEnd + 1
        while cursor <= range.upperBound {
            if Task.isCancelled {
                conn.cancel()
                return
            }
            let sliceEnd = min(range.upperBound, cursor + steadySliceSize - 1)
            let sliceData: Data
            do {
                (sliceData, _, _) = try await CryptomatorVault.shared.decryptByteRange(
                    driveFile: driveFile,
                    requestedRange: cursor...sliceEnd
                )
            } catch {
                conn.cancel()
                return
            }
            let isFinal = sliceEnd >= range.upperBound
            guard await sendRaw(sliceData, on: conn, isFinal: isFinal) else {
                conn.cancel()
                return
            }
            cursor = sliceEnd + 1
        }
        scheduleGracefulClose(conn)
    }

    private func sendRaw(_ data: Data, on conn: NWConnection, isFinal: Bool) async -> Bool {
        await withCheckedContinuation { cont in
            conn.send(
                content: data,
                contentContext: isFinal ? .finalMessage : .defaultMessage,
                isComplete: isFinal,
                completion: .contentProcessed { error in
                    cont.resume(returning: error == nil)
                }
            )
        }
    }

    private func scheduleGracefulClose(_ conn: NWConnection) {
        connQueue.asyncAfter(deadline: .now() + 1.5) {
            if conn.state != .cancelled {
                conn.cancel()
            }
        }
    }

    private static func injectReadOnlyPhoneMeta(_ htmlData: Data) -> Data {
        guard var html = String(data: htmlData, encoding: .utf8) else { return htmlData }
        let replacements: [(String, String)] = [
            ("<meta name=\"finder-token\" content=\"[^\"]*\">", "<meta name=\"finder-token\" content=\"\">"),
            ("<meta name=\"finder-phone\" content=\"[^\"]*\">", "<meta name=\"finder-phone\" content=\"1\">"),
            ("<meta name=\"finder-phone-token\" content=\"[^\"]*\">", "<meta name=\"finder-phone-token\" content=\"vault-readonly\">"),
            ("<meta name=\"finder-offline\" content=\"[^\"]*\">", ""),
        ]
        for (pattern, repl) in replacements {
            if let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let nsRange = NSRange(html.startIndex..<html.endIndex, in: html)
                html = rx.stringByReplacingMatches(in: html, options: [], range: nsRange, withTemplate: repl)
            }
        }
        if html.range(of: "name=\"finder-vault-readonly\"", options: .caseInsensitive) == nil,
           let range = html.range(of: "<head>", options: .caseInsensitive) {
            html.insert(contentsOf: "\n<meta name=\"finder-vault-readonly\" content=\"1\">", at: range.upperBound)
        }
        return Data(html.utf8)
    }

    private func sendHTTP(
        conn: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        contentLengthOverride: Int? = nil,
        extraHeaders: [String: String] = [:]
    ) {
        let noBodyStatus = status.hasPrefix("204") || status.hasPrefix("304")
        var headerLines = noBodyStatus
            ? ["HTTP/1.1 \(status)", "Connection: close"]
            : [
                "HTTP/1.1 \(status)",
                "Content-Type: \(contentType)",
                "Content-Length: \(contentLengthOverride ?? body.count)",
                "Connection: close",
            ]
        for (k, v) in extraHeaders { headerLines.append("\(k): \(v)") }
        let headData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        if body.isEmpty || noBodyStatus {
            conn.send(content: headData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    conn.cancel()
                } else {
                    self?.scheduleGracefulClose(conn)
                }
            })
            return
        }
        var payload = Data(capacity: headData.count + body.count)
        payload.append(headData)
        payload.append(body)
        conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            if error != nil {
                conn.cancel()
            } else {
                self?.scheduleGracefulClose(conn)
            }
        })
    }
}