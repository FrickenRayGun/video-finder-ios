import Foundation
import Network

final class LocalVaultProxy: ObservableObject {
    static let shared = LocalVaultProxy()

    @Published private(set) var port: UInt16 = 0
    @Published private(set) var isRunning: Bool = false

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.frickenraygun.videofinder.vaultproxy", qos: .userInitiated)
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

    func start() {
        guard listener == nil else { return }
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
            l.start(queue: queue)
        } catch {
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.port = 0
        }
    }

    func refreshMetadataCache() async throws {
        let vault = CryptomatorVault.shared
        let drive = DriveAuthManager.shared
        for name in ["Video Finder.html", "catalog.json", "manifest.json"] {
            let df = try await vault.resolveEncryptedFile(logicalRelPath: ".vf-mobile/\(name)", drive: drive)
            let plain = try await vault.decryptFullFile(driveFile: df, drive: drive)
            let dst = cacheDir.appendingPathComponent(name)
            try plain.write(to: dst, options: .atomic)
            if name == "manifest.json" {
                self.manifestCache = try? JSONDecoder().decode(ManifestPayload.self, from: plain)
            }
        }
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
        let method = String(parts[0])
        let target = String(parts[1])
        let pathOnly = target.split(separator: "?").first.map(String.init) ?? "/"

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
                sendHTTP(conn: conn, status: "200 OK", contentType: "text/html; charset=utf-8", body: patched)
                return
            }
            if pathOnly == "/api/state" || pathOnly == "/catalog" {
                let cat = try await loadOrFetchCached(name: "catalog.json")
                sendHTTP(conn: conn, status: "200 OK", contentType: "application/json; charset=utf-8", body: cat)
                return
            }
            if pathOnly.hasPrefix("/thumb/") {
                let id = String(pathOnly.dropFirst("/thumb/".count)).split(separator: ".").first.map(String.init) ?? ""
                let thumbData = try await fetchOrDecryptThumb(id: id)
                sendHTTP(conn: conn, status: "200 OK", contentType: "image/jpeg", body: thumbData, extraHeaders: ["Cache-Control": "private, max-age=86400"])
                return
            }
            if pathOnly.hasPrefix("/video/") || pathOnly.hasPrefix("/video-low/") || pathOnly.hasPrefix("/stream/") {
                let prefix = pathOnly.hasPrefix("/video-low/") ? "/video-low/" : (pathOnly.hasPrefix("/stream/") ? "/stream/" : "/video/")
                let id = String(pathOnly.dropFirst(prefix.count))
                try await serveEncryptedVideo(id: id, method: method, rangeHeader: headers["range"], conn: conn)
                return
            }
            sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Read-only Drive Vault mode\"}".utf8))
        } catch {
            let msg = "{\"error\":\"\(error.localizedDescription.replacingOccurrences(of: "\"", with: "'"))\"}"
            sendHTTP(conn: conn, status: "503 Service Unavailable", contentType: "application/json", body: Data(msg.utf8))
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
        let local = thumbsDir.appendingPathComponent("\(id).jpg")
        if let existing = try? Data(contentsOf: local), !existing.isEmpty {
            return existing
        }
        let df = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: ".vf-mobile/thumbs/\(id).jpg")
        let plain = try await CryptomatorVault.shared.decryptFullFile(driveFile: df)
        try plain.write(to: local, options: .atomic)
        return plain
    }

    private func serveEncryptedVideo(id: String, method: String, rangeHeader: String?, conn: NWConnection) async throws {
        if manifestCache == nil {
            let mData = try await loadOrFetchCached(name: "manifest.json")
            manifestCache = try JSONDecoder().decode(ManifestPayload.self, from: mData)
        }
        guard let entry = manifestCache?.videos[id] else {
            sendHTTP(conn: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"Video missing in vault manifest\"}".utf8))
            return
        }
        let driveFile = try await CryptomatorVault.shared.resolveEncryptedFile(logicalRelPath: entry.cloudRelPath)
        let mime = entry.mimeType ?? "video/mp4"

        let reqRange: ClosedRange<Int64>
        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
            let spec = rh.dropFirst(6).split(separator: ",").first ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            let start = Int64(bounds.first ?? "0") ?? 0
            if bounds.count > 1, !bounds[1].isEmpty, let end = Int64(bounds[1]) {
                reqRange = start...min(end, start + 4 * 1024 * 1024 - 1)
            } else {
                reqRange = start...(start + 2 * 1024 * 1024 - 1)
            }
        } else {
            reqRange = 0...(2 * 1024 * 1024 - 1)
        }

        let (chunk, totalPlain, actualRange) = try await CryptomatorVault.shared.decryptByteRange(
            driveFile: driveFile,
            requestedRange: reqRange
        )
        let extra = [
            "Accept-Ranges": "bytes",
            "Content-Range": "bytes \(actualRange.lowerBound)-\(actualRange.upperBound)/\(totalPlain)",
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
        conn.send(content: packet, completion: .contentProcessed { _ in conn.cancel() })
    }
}
