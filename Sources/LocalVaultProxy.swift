import Foundation
import Network

final class LocalVaultProxy: ObservableObject {
    static let shared = LocalVaultProxy()

    @Published private(set) var port: UInt16 = 0
    @Published private(set) var isRunning: Bool = false

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.frickenraygun.videofinder.vaultproxy", qos: .userInitiated)
    private let manifestLock = NSLock()
    private let cacheDir: URL

    private struct ManifestPayload: Decodable {
        struct Entry: Decodable {
            let cloudRelPath: String
            let thumbRelPath: String?
            let size: Int64?
            let mimeType: String?
        }
        let videos: [String: Entry]
    }

    private var manifestCache: ManifestPayload?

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

    func start() {
        queue.async { [weak self] in
            guard let self = self, self.listener == nil else { return }
            do {
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                params.requiredInterfaceType = .loopback
                let l = try NWListener(using: params, on: .any)
                l.stateUpdateHandler = { [weak self] state in
                    guard let self = self else { return }
                    switch state {
                    case .ready:
                        let p = l.port?.rawValue ?? 0
                        DispatchQueue.main.async {
                            self.port = p
                            self.isRunning = p > 0
                        }
                    case .failed, .cancelled:
                        if self.listener === l {
                            self.listener = nil
                        }
                        DispatchQueue.main.async {
                            self.isRunning = false
                            self.port = 0
                        }
                    default:
                        break
                    }
                }
                l.newConnectionHandler = { [weak self] conn in self?.handleConnection(conn) }
                self.listener = l
                l.start(queue: self.queue)
            } catch {
                self.listener = nil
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
            DispatchQueue.main.async {
                self.isRunning = false
                self.port = 0
            }
        }
    }

    func refreshMetadataCache() async throws {
        let vault = CryptomatorVault.shared
        let drive = DriveAuthManager.shared
        vault.clearResolutionCache()
        for name in ["Video Finder.html", "catalog.json", "manifest.json"] {
            let df = try await vault.resolveEncryptedFile(logicalRelPath: ".vf-mobile/\(name)", drive: drive)
            let plain = try await vault.decryptFullFile(driveFile: df, drive: drive)
            let dst = cacheDir.appendingPathComponent(name)
            try plain.write(to: dst, options: .atomic)
            if name == "manifest.json" {
                let decoded = try? JSONDecoder().decode(ManifestPayload.self, from: plain)
                manifestLock.lock()
                self.manifestCache = decoded
                manifestLock.unlock()
            }
        }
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

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 32768) { [weak self] data, _, _, error in
            guard let self = self, let data = data, error == nil,
                  let rawReq = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            Task { await self.routeRequest(rawReq: rawReq, conn: conn) }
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
            if pathOnly == "/" || pathOnly == "/index.html" {
                let html = try await loadOrFetchCached(name: "Video Finder.html")
                let patched = Self.injectReadOnlyPhoneMeta(html)
                sendHTTP(conn: conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: method == "HEAD" ? Data() : patched, contentLengthOverride: patched.count)
                return
            }
            if pathOnly == "/api/state" || pathOnly == "/catalog" {
                let cat = try await loadOrFetchCached(name: "catalog.json")
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: method == "HEAD" ? Data() : cat, contentLengthOverride: cat.count)
                return
            }
            if pathOnly.hasPrefix("/thumb/") {
                if queryOnly.contains("sprite=") {
                    sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Sprites unavailable in Drive Vault mode\"}".utf8))
                    return
                }
                let rawId = String(pathOnly.dropFirst("/thumb/".count)).split(separator: ".").first.map(String.init) ?? ""
                let id = rawId.removingPercentEncoding ?? rawId
                let thumbData = try await fetchOrDecryptThumb(id: id)
                sendHTTP(conn: conn, status: "200 OK", contentType: "image/jpeg", body: method == "HEAD" ? Data() : thumbData, contentLengthOverride: thumbData.count, extraHeaders: ["Cache-Control": "private, max-age=86400"])
                return
            }
            if pathOnly.hasPrefix("/video/") || pathOnly.hasPrefix("/video-low/") || pathOnly.hasPrefix("/stream/") {
                let prefix = pathOnly.hasPrefix("/video-low/") ? "/video-low/" : (pathOnly.hasPrefix("/stream/") ? "/stream/" : "/video/")
                let rawId = String(pathOnly.dropFirst(prefix.count))
                let id = rawId.removingPercentEncoding ?? rawId
                try await serveEncryptedVideo(id: id, method: method, rangeHeader: headers["range"], conn: conn)
                return
            }
            sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Read-only Drive Vault mode\"}".utf8))
        } catch {
            let errObj = (try? JSONSerialization.data(withJSONObject: ["error": error.localizedDescription])) ?? Data("{\"error\":\"Drive Vault error\"}".utf8)
            sendHTTP(conn: conn, status: "503 Service Unavailable", contentType: "application/json", body: errObj)
        }
    }

    private func loadOrFetchCached(name: String) async throws -> Data {
        let local = cacheDir.appendingPathComponent(name)
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            return existing
        }
        try await refreshMetadataCache()
        return try Data(contentsOf: local)
    }

    private func fetchOrDecryptThumb(id: String) async throws -> Data {
        let thumbsDir = cacheDir.appendingPathComponent("thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbsDir, withIntermediateDirectories: true)
        let safeFile = id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "..", with: "_")
        let local = thumbsDir.appendingPathComponent("\(safeFile).jpg")
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            return existing
        }
        let manifestThumbPath = (try? await getManifestEntry(for: id))?.thumbRelPath
        let relPath = (manifestThumbPath?.isEmpty == false) ? manifestThumbPath! : ".vf-mobile/thumbs/\(id).jpg"
        let df = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: relPath)
        let plain = try await CryptomatorVault.shared.decryptFullFile(driveFile: df)
        try plain.write(to: local, options: .atomic)
        return plain
    }

    private func serveEncryptedVideo(id: String, method: String, rangeHeader: String?, conn: NWConnection) async throws {
        guard let entry = try await getManifestEntry(for: id) else {
            sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Video missing in vault manifest\"}".utf8))
            return
        }
        let driveFile = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: entry.cloudRelPath)
        let totalPlain = try CryptomatorVault.shared.plaintextSize(for: driveFile)
        let mime = entry.mimeType ?? "video/mp4"

        if method == "HEAD" && rangeHeader == nil {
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

        if rangeHeader == nil && totalPlain > 0 && totalPlain <= 4 * 1024 * 1024 {
            let (chunk, _, _) = try await CryptomatorVault.shared.decryptByteRange(
                driveFile: driveFile,
                requestedRange: 0...(totalPlain - 1)
            )
            sendHTTP(
                conn: conn,
                status: "200 OK",
                contentType: mime,
                body: method == "HEAD" ? Data() : chunk,
                contentLengthOverride: chunk.count,
                extraHeaders: ["Accept-Ranges": "bytes"]
            )
            return
        }

        let reqRange: ClosedRange<Int64>
        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
            let spec = rh.dropFirst(6).split(separator: ",").first ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            let firstPart = bounds.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let secondPart = bounds.count > 1 ? bounds[1].trimmingCharacters(in: .whitespaces) : ""
            if firstPart.isEmpty, let suffixLen = Int64(secondPart), suffixLen > 0, totalPlain > 0 {
                let clampedLen = min(suffixLen, 4 * 1024 * 1024)
                let start = max(0, totalPlain - clampedLen)
                reqRange = start...(totalPlain - 1)
            } else {
                let start = max(0, Int64(firstPart) ?? 0)
                if !secondPart.isEmpty, let end = Int64(secondPart), end >= start {
                    reqRange = start...min(end, start + 4 * 1024 * 1024 - 1)
                } else {
                    reqRange = start...(start + 2 * 1024 * 1024 - 1)
                }
            }
        } else {
            reqRange = 0...(2 * 1024 * 1024 - 1)
        }

        let (chunk, resolvedTotal, actualRange) = try await CryptomatorVault.shared.decryptByteRange(
            driveFile: driveFile,
            requestedRange: reqRange
        )
        let extra = [
            "Accept-Ranges": "bytes",
            "Content-Range": "bytes \(actualRange.lowerBound)-\(actualRange.upperBound)/\(resolvedTotal)",
        ]
        sendHTTP(
            conn: conn,
            status: "206 Partial Content",
            contentType: mime,
            body: method == "HEAD" ? Data() : chunk,
            contentLengthOverride: chunk.count,
            extraHeaders: extra
        )
    }

    private static func injectReadOnlyPhoneMeta(_ htmlData: Data) -> Data {
        guard var html = String(data: htmlData, encoding: .utf8) else { return htmlData }
        let meta = """
        <meta name="finder-phone" content="1">
        <meta name="finder-phone-token" content="vault-readonly">
        <meta name="finder-vault-readonly" content="1">
        """
        if let range = html.range(of: "<head>", options: .caseInsensitive) {
            html.insert(contentsOf: "\n" + meta, at: range.upperBound)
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
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(contentLengthOverride ?? body.count)",
            "Connection: close",
        ]
        for (k, v) in extraHeaders { headerLines.append("\(k): \(v)") }
        let headData = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        var packet = headData
        packet.append(body)
        conn.send(content: packet, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
            if error != nil {
                conn.cancel()
            } else {
                self.queue.asyncAfter(deadline: .now() + 0.25) {
                    conn.cancel()
                }
            }
        })
    }
}