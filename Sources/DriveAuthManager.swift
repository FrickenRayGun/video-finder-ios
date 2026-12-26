import Foundation
import AuthenticationServices
import CryptoKit
import Security
import UIKit

final class DriveAuthManager: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = DriveAuthManager()

    @Published private(set) var isSignedIn: Bool = false
    @Published private(set) var userEmail: String = ""
    @Published var authError: String?

    static let defaultClientID = "164265947918-fru5hs2q8n86a491jlitgprtdg37m2rb.apps.googleusercontent.com"

    var clientID: String {
        get {
            let saved = UserDefaults.standard.string(forKey: "vfDriveClientID")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return saved.isEmpty ? Self.defaultClientID : saved
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "vfDriveClientID") }
    }

    private var redirectScheme: String {
        let parts = clientID.split(separator: ".")
        return parts.reversed().joined(separator: ".")
    }

    private var redirectURI: String {
        "\(redirectScheme):/oauth2redirect"
    }

    private let keychainService = "com.frickenraygun.videofinder.drive"
    private let refreshAccount = "google_refresh_token"
    private let tokenLock = NSLock()
    private var cachedAccessToken: String?
    private var accessTokenExpiry: Date = .distantPast
    private var inFlightRefresh: (id: UUID, task: Task<String, Error>)?
    private var activeAuthSession: ASWebAuthenticationSession?

    private lazy var driveSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 120
        return URLSession(configuration: cfg)
    }()

    override init() {
        super.init()
        self.isSignedIn = (readKeychain(account: refreshAccount) != nil)
        self.userEmail = UserDefaults.standard.string(forKey: "vfDriveUserEmail") ?? ""
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }

    @MainActor
    func signIn() async throws {
        let cid = clientID
        guard !cid.isEmpty else {
            throw NSError(domain: "DriveAuth", code: 1, userInfo: [NSLocalizedDescriptionKey: "Enter your Google OAuth iOS Client ID first."])
        }

        let verifier = Self.randomURLSafeString(length: 64)
        let challenge = Self.codeChallenge(for: verifier)

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: cid),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: "https://www.googleapis.com/auth/drive.readonly email"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent"),
        ]

        let callbackURL: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: comps.url!, callbackURLScheme: redirectScheme) { [weak self] url, error in
                DispatchQueue.main.async {
                    self?.activeAuthSession = nil
                }
                if let error = error {
                    cont.resume(throwing: error)
                } else if let url = url {
                    cont.resume(returning: url)
                } else {
                    cont.resume(throwing: URLError(.badServerResponse))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.activeAuthSession = session
            if !session.start() {
                self.activeAuthSession = nil
                cont.resume(throwing: NSError(domain: "DriveAuth", code: 4, userInfo: [NSLocalizedDescriptionKey: "Could not start Google sign-in session."]))
            }
        }

        guard let code = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value else {
            throw NSError(domain: "DriveAuth", code: 2, userInfo: [NSLocalizedDescriptionKey: "Missing OAuth authorization code."])
        }

        try await exchangeCode(code, verifier: verifier, clientID: cid)
    }

    func signOut() {
        deleteKeychain(account: refreshAccount)
        tokenLock.lock()
        cachedAccessToken = nil
        accessTokenExpiry = .distantPast
        let pending = inFlightRefresh?.task
        inFlightRefresh = nil
        tokenLock.unlock()
        pending?.cancel()
        UserDefaults.standard.removeObject(forKey: "vfDriveUserEmail")
        DispatchQueue.main.async {
            self.isSignedIn = false
            self.userEmail = ""
            self.authError = nil
        }
    }

    func invalidateCachedAccessToken(matching staleToken: String? = nil) {
        tokenLock.lock()
        if staleToken == nil || cachedAccessToken == staleToken {
            cachedAccessToken = nil
            accessTokenExpiry = .distantPast
        }
        tokenLock.unlock()
    }

    func validAccessToken(forceRefresh: Bool = false) async throws -> String {
        tokenLock.lock()
        if !forceRefresh, let token = cachedAccessToken, Date() < accessTokenExpiry.addingTimeInterval(-60) {
            tokenLock.unlock()
            return token
        }
        if let existing = inFlightRefresh {
            tokenLock.unlock()
            return try await existing.task.value
        }
        let cid = clientID
        let reqID = UUID()
        let task = Task<String, Error> { [weak self] in
            guard let self = self else { throw URLError(.cancelled) }
            defer {
                self.tokenLock.lock()
                if self.inFlightRefresh?.id == reqID { self.inFlightRefresh = nil }
                self.tokenLock.unlock()
            }
            guard let refresh = self.readKeychain(account: self.refreshAccount), !refresh.isEmpty else {
                throw NSError(domain: "DriveAuth", code: 401, userInfo: [NSLocalizedDescriptionKey: "Google Drive is not signed in."])
            }
            var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let body = [
                "client_id=\(Self.urlEncode(cid))",
                "grant_type=refresh_token",
                "refresh_token=\(Self.urlEncode(refresh))",
            ].joined(separator: "&")
            req.httpBody = body.data(using: .utf8)

            let (data, resp) = try await self.driveSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = json["access_token"] as? String else {
                let detail = String(data: data, encoding: .utf8) ?? ""
                let lowerDetail = detail.lowercased()
                if lowerDetail.contains("invalid_grant") || lowerDetail.contains("unauthorized_client") {
                    await MainActor.run {
                        self.authError = "Google Drive sign-in expired. Open Settings to sign in again."
                    }
                }
                throw NSError(domain: "DriveAuth", code: 401, userInfo: [NSLocalizedDescriptionKey: "Failed to refresh Google Drive token. \(detail)"])
            }
            let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3500
            self.tokenLock.lock()
            self.cachedAccessToken = token
            self.accessTokenExpiry = Date().addingTimeInterval(expiresIn)
            self.tokenLock.unlock()
            await MainActor.run {
                if self.authError != nil { self.authError = nil }
            }
            return token
        }
        inFlightRefresh = (reqID, task)
        tokenLock.unlock()
        return try await task.value
    }

    private func exchangeCode(_ code: String, verifier: String, clientID: String) async throws {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let body = [
            "client_id=\(Self.urlEncode(clientID))",
            "code=\(Self.urlEncode(code))",
            "code_verifier=\(Self.urlEncode(verifier))",
            "grant_type=authorization_code",
            "redirect_uri=\(Self.urlEncode(redirectURI))",
        ].joined(separator: "&")
        req.httpBody = body.data(using: .utf8)

        let (data, resp) = try await self.driveSession.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String else {
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "DriveAuth", code: 3, userInfo: [NSLocalizedDescriptionKey: "OAuth token exchange failed. \(detail)"])
        }
        if let refresh = json["refresh_token"] as? String, !refresh.isEmpty {
            saveKeychain(account: refreshAccount, value: refresh)
        }
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3500
        tokenLock.lock()
        self.cachedAccessToken = access
        self.accessTokenExpiry = Date().addingTimeInterval(expiresIn)
        tokenLock.unlock()
        await MainActor.run {
            self.isSignedIn = true
            self.authError = nil
        }
    }

    struct DriveFile: Codable {
        let id: String
        let name: String
        let mimeType: String
        let size: String?
        var byteSize: Int64 { Int64(size ?? "0") ?? 0 }
    }

    private struct DriveListResponse: Decodable {
        let files: [DriveFile]
    }

    private func authorizedData(for requestBuilder: (String) -> URLRequest) async throws -> (Data, HTTPURLResponse) {
        let retryableStatuses: Set<Int> = [429, 500, 502, 503, 504]
        let backoffDelays: [UInt64] = [350_000_000, 850_000_000, 1_700_000_000]
        var didRefresh401 = false

        for attempt in 0...backoffDelays.count {
            try Task.checkCancellation()
            let token = try await validAccessToken(forceRefresh: false)
            let data: Data
            let resp: URLResponse
            do {
                (data, resp) = try await driveSession.data(for: requestBuilder(token))
            } catch let urlErr as URLError where attempt < backoffDelays.count &&
                (urlErr.code == .timedOut || urlErr.code == .networkConnectionLost) {
                try await Task.sleep(nanoseconds: backoffDelays[attempt])
                continue
            }

            guard let http = resp as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }

            if http.statusCode == 401 && !didRefresh401 {
                didRefresh401 = true
                invalidateCachedAccessToken(matching: token)
                _ = try await validAccessToken(forceRefresh: true)
                continue
            }

            if retryableStatuses.contains(http.statusCode) && attempt < backoffDelays.count {
                let retryAfterSec = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 0
                let delayNs = retryAfterSec > 0
                    ? UInt64(min(10.0, max(0.25, retryAfterSec)) * 1_000_000_000)
                    : backoffDelays[attempt]
                try await Task.sleep(nanoseconds: delayNs)
                continue
            }

            return (data, http)
        }

        throw URLError(.cannotLoadFromNetwork)
    }

    func findChild(named name: String, inParent parentID: String, foldersOnly: Bool = false) async throws -> DriveFile? {
        let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        var q = "'\(parentID)' in parents and name = '\(escaped)' and trashed = false"
        if foldersOnly {
            q += " and mimeType = 'application/vnd.google-apps.folder'"
        }
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: q),
            URLQueryItem(name: "orderBy", value: "modifiedTime desc"),
            URLQueryItem(name: "fields", value: "files(id,name,mimeType,size)"),
            URLQueryItem(name: "pageSize", value: "5"),
        ]
        let url = comps.url!
        let (data, http) = try await authorizedData { token in
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return req
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "DriveAuth", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Google Drive lookup failed (HTTP \(http.statusCode))."])
        }
        return try JSONDecoder().decode(DriveListResponse.self, from: data).files.first
    }

    func findFolderByPath(_ components: [String]) async throws -> DriveFile? {
        var parent = "root"
        var current: DriveFile?
        for part in components where !part.isEmpty {
            guard let found = try await findChild(named: part, inParent: parent, foldersOnly: true) else { return nil }
            current = found
            parent = found.id
        }
        return current
    }

    func downloadBytes(fileID: String, byteRange: ClosedRange<Int64>? = nil) async throws -> Data {
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files/\(fileID)")!
        comps.queryItems = [URLQueryItem(name: "alt", value: "media")]
        let url = comps.url!
        let (data, http) = try await authorizedData { token in
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let r = byteRange {
                req.setValue("bytes=\(r.lowerBound)-\(r.upperBound)", forHTTPHeaderField: "Range")
            }
            return req
        }
        guard (200...299).contains(http.statusCode) else {
            throw NSError(domain: "DriveAuth", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "Google Drive download failed (HTTP \(http.statusCode))."])
        }
        return data
    }

    private func saveKeychain(account: String, value: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private func readKeychain(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func deleteKeychain(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func randomURLSafeString(length: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func codeChallenge(for verifier: String) -> String {
        let hash = SHA256.hash(data: Data(verifier.utf8))
        return Data(hash).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static let formAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func urlEncode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? s
    }
}