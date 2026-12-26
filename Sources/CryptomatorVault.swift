import Foundation
import CryptoKit
import CommonCrypto
import Security

final class CryptomatorVault: ObservableObject {
    static let shared = CryptomatorVault()

    @Published private(set) var isUnlocked: Bool = false
    @Published var vaultDriveFolderPath: String {
        didSet {
            UserDefaults.standard.set(vaultDriveFolderPath, forKey: "vfVaultDriveFolderPath")
            if oldValue != vaultDriveFolderPath {
                clearAllCaches(includeRoots: true)
            }
        }
    }

    private struct ChunkCacheKey: Hashable {
        let fileID: String
        let chunkIndex: Int64
    }

    private struct PersistedResolutionCache: Codable {
        let vaultPath: String
        let vaultRootID: String?
        let dFolderID: String?
        let prefixFolderCache: [String: String]
        let dirCache: [String: String]
        let logicalDirIDCache: [String: String]
        let fileCache: [String: DriveAuthManager.DriveFile]
    }

    private var encKey: Data?
    private var macKey: Data?
    private var vaultRootID: String?
    private var dFolderID: String?
    private var prefixFolderCache: [String: String] = [:]
    private var dirCache: [String: String] = [:]
    private var logicalDirIDCache: [String: String] = [:]
    private var fileCache: [String: DriveAuthManager.DriveFile] = [:]
    private var headerCache: [String: (nonce: Data, key: SymmetricKey)] = [:]
    private var inFlightResolutions: [String: (id: UUID, task: Task<DriveAuthManager.DriveFile, Error>)] = [:]
    private var missingPathCache: [String: Date] = [:]
    private let missingPathTTL: TimeInterval = 60.0
    private var chunkCache: [ChunkCacheKey: Data] = [:]
    private var chunkCacheOrder: [ChunkCacheKey] = []
    private var inFlightPrefetches: Set<ChunkCacheKey> = []
    private let maxCachedChunks = 1024 // ~32 MiB decrypted 32 KiB chunks
    private let cacheLock = NSLock()
    private let persistQueue = DispatchQueue(label: "com.frickenraygun.videofinder.vault.persist", qos: .utility)
    private var pendingPersistWork: DispatchWorkItem?
    private let resolutionCacheURL: URL

    private let keychainService = "com.frickenraygun.videofinder.vault"
    private let masterAccount = "cryptomator_masterkey_64b"

    init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        let dir = caches.appendingPathComponent("vf_vault_cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.resolutionCacheURL = dir.appendingPathComponent("resolution_cache.json")
        self.vaultDriveFolderPath = UserDefaults.standard.string(forKey: "vfVaultDriveFolderPath") ?? "VF Archive"
        if let saved = readMasterKey(), saved.count == 64 {
            self.encKey = saved.prefix(32)
            self.macKey = saved.suffix(32)
            self.isUnlocked = true
        }
        loadPersistedResolutionCache()
    }

    private func loadPersistedResolutionCache() {
        guard let data = try? Data(contentsOf: resolutionCacheURL),
              let saved = try? JSONDecoder().decode(PersistedResolutionCache.self, from: data),
              saved.vaultPath == vaultDriveFolderPath else { return }
        cacheLock.lock()
        vaultRootID = saved.vaultRootID
        dFolderID = saved.dFolderID
        prefixFolderCache = saved.prefixFolderCache
        dirCache = saved.dirCache
        logicalDirIDCache = saved.logicalDirIDCache
        fileCache = saved.fileCache
        cacheLock.unlock()
    }

    private func schedulePersistResolutionCache() {
        persistQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingPersistWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.cacheLock.lock()
                let cappedFiles: [String: DriveAuthManager.DriveFile]
                if self.fileCache.count > 500 {
                    let keepKeys = Array(self.fileCache.keys).suffix(500)
                    cappedFiles = Dictionary(uniqueKeysWithValues: keepKeys.compactMap { k in
                        self.fileCache[k].map { (k, $0) }
                    })
                } else {
                    cappedFiles = self.fileCache
                }
                let snap = PersistedResolutionCache(
                    vaultPath: self.vaultDriveFolderPath,
                    vaultRootID: self.vaultRootID,
                    dFolderID: self.dFolderID,
                    prefixFolderCache: self.prefixFolderCache,
                    dirCache: self.dirCache,
                    logicalDirIDCache: self.logicalDirIDCache,
                    fileCache: cappedFiles
                )
                self.cacheLock.unlock()
                if let encoded = try? JSONEncoder().encode(snap) {
                    try? encoded.write(to: self.resolutionCacheURL, options: .atomic)
                }
            }
            self.pendingPersistWork = work
            self.persistQueue.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }

    private func clearAllCaches(includeRoots: Bool) {
        cacheLock.lock()
        if includeRoots {
            vaultRootID = nil
            dFolderID = nil
        }
        prefixFolderCache.removeAll()
        dirCache.removeAll()
        logicalDirIDCache.removeAll()
        fileCache.removeAll()
        headerCache.removeAll()
        chunkCache.removeAll()
        chunkCacheOrder.removeAll()
        inFlightPrefetches.removeAll()
        missingPathCache.removeAll()
        cacheLock.unlock()
        persistQueue.async { [weak self] in
            guard let self = self else { return }
            self.pendingPersistWork?.cancel()
            try? FileManager.default.removeItem(at: self.resolutionCacheURL)
        }
    }

    func unlockWithPassword(_ password: String, drive: DriveAuthManager = .shared) async throws {
        let parts = vaultDriveFolderPath.split(separator: "/").map(String.init)
        guard let vaultFolder = try await drive.findFolderByPath(parts) else {
            throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Vault folder '\(vaultDriveFolderPath)' not found in Google Drive."])
        }
        guard let mkFile = try await drive.findChild(named: "masterkey.cryptomator", inParent: vaultFolder.id) else {
            throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "masterkey.cryptomator not found in vault."])
        }
        let mkData = try await drive.downloadBytes(fileID: mkFile.id)
        let (enc, mac) = try Self.unwrapMasterkey(jsonData: mkData, password: password)

        var combined = Data()
        combined.append(enc)
        combined.append(mac)
        saveMasterKey(combined)

        clearAllCaches(includeRoots: true)
        cacheLock.lock()
        self.encKey = enc
        self.macKey = mac
        self.vaultRootID = vaultFolder.id
        cacheLock.unlock()
        schedulePersistResolutionCache()

        await MainActor.run { self.isUnlocked = true }
    }

    func lockAndForgetKey() {
        deleteMasterKey()
        cacheLock.lock()
        encKey = nil
        macKey = nil
        cacheLock.unlock()
        clearAllCaches(includeRoots: true)
        DispatchQueue.main.async { self.isUnlocked = false }
    }

    func clearResolutionCache() {
        clearAllCaches(includeRoots: true)
    }

    func invalidateFile(logicalRelPath: String) {
        let clean = logicalRelPath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        cacheLock.lock()
        missingPathCache.removeValue(forKey: clean)
        if let df = fileCache.removeValue(forKey: clean) {
            headerCache.removeValue(forKey: df.id)
            chunkCache = chunkCache.filter { $0.key.fileID != df.id }
            chunkCacheOrder.removeAll { $0.fileID == df.id }
        }
        cacheLock.unlock()
        schedulePersistResolutionCache()
    }

    func invalidateFileCachePrefix(_ prefix: String) {
        let cleanPrefix = prefix
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        cacheLock.lock()
        missingPathCache = missingPathCache.filter { k, _ in
            !(k == cleanPrefix || k.hasPrefix(cleanPrefix + "/"))
        }
        let matching = fileCache.keys.filter { $0 == cleanPrefix || $0.hasPrefix(cleanPrefix + "/") }
        for k in matching {
            if let df = fileCache.removeValue(forKey: k) {
                headerCache.removeValue(forKey: df.id)
                chunkCache = chunkCache.filter { $0.key.fileID != df.id }
                chunkCacheOrder.removeAll { $0.fileID == df.id }
            }
        }
        cacheLock.unlock()
        schedulePersistResolutionCache()
    }

    private func dirCacheKeyLocked(for dirID: String) -> String? {
        guard let enc = self.encKey, let mac = self.macKey,
              let dirSIV = try? AESSIV.encrypt(plaintext: Data(dirID.utf8), ad: [], encKey: enc, macKey: mac) else {
            return nil
        }
        let sha1 = Insecure.SHA1.hash(data: dirSIV)
        let b32 = Self.base32Encode(Data(sha1))
        let prefix = String(b32.prefix(2))
        let suffix = String(b32.dropFirst(2))
        return "\(prefix)/\(suffix)"
    }

    private func invalidateAncestorsForMissingPath(clean: String) -> Bool {
        let segments = clean.split(separator: "/").map(String.init)
        let dirSegments = segments.count > 1 ? Array(segments.dropLast()) : []
        var removedAny = false
        cacheLock.lock()
        if let df = fileCache.removeValue(forKey: clean) {
            headerCache.removeValue(forKey: df.id)
            removedAny = true
        }
        var staleDirIDs: [String] = []
        if !dirSegments.isEmpty {
            var running = ""
            for seg in dirSegments {
                running = running.isEmpty ? seg : "\(running)/\(seg)"
                if let dirID = logicalDirIDCache.removeValue(forKey: running) {
                    staleDirIDs.append(dirID)
                    removedAny = true
                }
            }
        }
        for dirID in staleDirIDs {
            if let key = dirCacheKeyLocked(for: dirID), dirCache.removeValue(forKey: key) != nil {
                removedAny = true
            }
        }
        if (dirSegments.isEmpty || staleDirIDs.isEmpty), let rootKey = dirCacheKeyLocked(for: ""), dirCache.removeValue(forKey: rootKey) != nil {
            removedAny = true
        }
        cacheLock.unlock()
        if removedAny {
            schedulePersistResolutionCache()
        }
        return removedAny
    }

    func resolveEncryptedFile(logicalRelPath: String, drive: DriveAuthManager = .shared) async throws -> DriveAuthManager.DriveFile {
        let clean = logicalRelPath
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        cacheLock.lock()
        if let hit = fileCache[clean] {
            cacheLock.unlock()
            return hit
        }
        if let missedAt = missingPathCache[clean] {
            if Date().timeIntervalSince(missedAt) < missingPathTTL {
                cacheLock.unlock()
                throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Encrypted file not found (cached 404)."])
            }
            missingPathCache.removeValue(forKey: clean)
        }
        if let existing = inFlightResolutions[clean] {
            cacheLock.unlock()
            return try await existing.task.value
        }
        let taskID = UUID()
        let task = Task<DriveAuthManager.DriveFile, Error> { [weak self] in
            guard let self = self else { throw URLError(.cancelled) }
            defer {
                self.cacheLock.lock()
                if self.inFlightResolutions[clean]?.id == taskID {
                    self.inFlightResolutions.removeValue(forKey: clean)
                }
                self.cacheLock.unlock()
            }
            do {
                return try await self.resolveEncryptedFileUncached(clean: clean, drive: drive)
            } catch let err as NSError where err.code == 404 {
                // Retry once after surgically invalidating ONLY this path and its parent directory entries,
                // never wiping active video chunkCache/headerCache or unrelated resolved files.
                if self.invalidateAncestorsForMissingPath(clean: clean) {
                    do {
                        return try await self.resolveEncryptedFileUncached(clean: clean, drive: drive)
                    } catch let retryErr as NSError where retryErr.code == 404 {
                        self.recordMissingPath(clean)
                        throw retryErr
                    }
                }
                self.recordMissingPath(clean)
                throw err
            }
        }
        inFlightResolutions[clean] = (taskID, task)
        cacheLock.unlock()
        return try await task.value
    }

    private func recordMissingPath(_ clean: String) {
        let now = Date()
        cacheLock.lock()
        if missingPathCache.count >= 500 {
            let cutoff = now.addingTimeInterval(-missingPathTTL)
            missingPathCache = missingPathCache.filter { $0.value > cutoff }
            if missingPathCache.count >= 500 {
                missingPathCache.removeAll()
            }
        }
        missingPathCache[clean] = now
        cacheLock.unlock()
    }

    private func resolveEncryptedFileUncached(clean: String, drive: DriveAuthManager) async throws -> DriveAuthManager.DriveFile {
        cacheLock.lock()
        let rootID = vaultRootID
        cacheLock.unlock()

        let vRoot: String
        if let rootID = rootID {
            vRoot = rootID
        } else {
            let parts = vaultDriveFolderPath.split(separator: "/").map(String.init)
            guard let vf = try await drive.findFolderByPath(parts) else {
                throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Vault folder missing on Drive."])
            }
            vRoot = vf.id
            cacheLock.lock()
            self.vaultRootID = vRoot
            cacheLock.unlock()
        }

        let segments = clean.split(separator: "/").map(String.init)
        guard let fileName = segments.last else { throw URLError(.badURL) }
        let dirSegments = Array(segments.dropLast())

        var currentDirID = ""
        var startIdx = 0
        if !dirSegments.isEmpty {
            cacheLock.lock()
            for depth in stride(from: dirSegments.count, through: 1, by: -1) {
                let candidatePath = dirSegments.prefix(depth).joined(separator: "/")
                if let cachedID = logicalDirIDCache[candidatePath] {
                    currentDirID = cachedID
                    startIdx = depth
                    break
                }
            }
            cacheLock.unlock()
        }

        if startIdx < dirSegments.count {
            var runningPath = startIdx > 0 ? dirSegments.prefix(startIdx).joined(separator: "/") : ""
            for i in startIdx..<dirSegments.count {
                let dirName = dirSegments[i]
                let encDirName = shortenIfNeeded(try encryptName(dirName, dirID: currentDirID) + ".c9r")
                let dirFolder = try await findVaultEntry(
                    encryptedName: encDirName,
                    dirID: currentDirID,
                    vaultRootID: vRoot,
                    drive: drive,
                    expectDirectory: true
                )
                guard let dirFile = try await drive.findChild(named: "dir.c9r", inParent: dirFolder.id) else {
                    throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Missing dir.c9r for \(dirName)"])
                }
                let dirBytes = try await drive.downloadBytes(fileID: dirFile.id)
                guard let nextID = String(data: dirBytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !nextID.isEmpty else {
                    throw NSError(domain: "CryptomatorVault", code: 500, userInfo: [NSLocalizedDescriptionKey: "Invalid dir.c9r payload"])
                }
                currentDirID = nextID
                runningPath = runningPath.isEmpty ? dirName : "\(runningPath)/\(dirName)"
                cacheLock.lock()
                logicalDirIDCache[runningPath] = nextID
                cacheLock.unlock()
            }
        }

        let encFileName = shortenIfNeeded(try encryptName(fileName, dirID: currentDirID) + ".c9r")
        let resolved = try await findVaultEntry(
            encryptedName: encFileName,
            dirID: currentDirID,
            vaultRootID: vRoot,
            drive: drive,
            expectDirectory: false
        )

        cacheLock.lock()
        fileCache[clean] = resolved
        cacheLock.unlock()
        schedulePersistResolutionCache()
        return resolved
    }

    private func findVaultEntry(
        encryptedName: String,
        dirID: String,
        vaultRootID: String,
        drive: DriveAuthManager,
        expectDirectory: Bool = false
    ) async throws -> DriveAuthManager.DriveFile {
        cacheLock.lock()
        let enc = self.encKey
        let mac = self.macKey
        cacheLock.unlock()
        guard let enc = enc, let mac = mac else {
            throw NSError(domain: "CryptomatorVault", code: 401, userInfo: [NSLocalizedDescriptionKey: "Vault is locked."])
        }

        let dirSIV = try AESSIV.encrypt(plaintext: Data(dirID.utf8), ad: [], encKey: enc, macKey: mac)
        let sha1 = Insecure.SHA1.hash(data: dirSIV)
        let b32 = Self.base32Encode(Data(sha1))
        let prefix = String(b32.prefix(2))
        let suffix = String(b32.dropFirst(2))

        let dirCacheKey = "\(prefix)/\(suffix)"
        let targetFolderID: String
        cacheLock.lock()
        let cachedFolder = dirCache[dirCacheKey]
        cacheLock.unlock()

        if let cachedFolder = cachedFolder {
            targetFolderID = cachedFolder
        } else {
            cacheLock.lock()
            let cachedPrefixID = prefixFolderCache[prefix]
            let cachedD = dFolderID
            cacheLock.unlock()

            let prefixID: String
            if let cachedPrefixID = cachedPrefixID {
                prefixID = cachedPrefixID
            } else {
                let dID: String
                if let cachedD = cachedD {
                    dID = cachedD
                } else {
                    guard let dFolder = try await drive.findChild(named: "d", inParent: vaultRootID, foldersOnly: true) else {
                        throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Vault 'd' directory not found."])
                    }
                    dID = dFolder.id
                    cacheLock.lock()
                    dFolderID = dID
                    cacheLock.unlock()
                }
                guard let pFolder = try await drive.findChild(named: prefix, inParent: dID, foldersOnly: true) else {
                    throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Encrypted directory \(dirCacheKey) not found."])
                }
                prefixID = pFolder.id
                cacheLock.lock()
                prefixFolderCache[prefix] = prefixID
                cacheLock.unlock()
            }

            guard let sFolder = try await drive.findChild(named: suffix, inParent: prefixID, foldersOnly: true) else {
                throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Encrypted directory \(dirCacheKey) not found."])
            }
            targetFolderID = sFolder.id
            cacheLock.lock()
            dirCache[dirCacheKey] = targetFolderID
            cacheLock.unlock()
        }

        if let direct = try await drive.findChild(named: encryptedName, inParent: targetFolderID, foldersOnly: expectDirectory) {
            if !expectDirectory && direct.mimeType == "application/vnd.google-apps.folder",
               let contents = try await drive.findChild(named: "contents.c9r", inParent: direct.id) {
                return contents
            }
            return direct
        }
        throw NSError(domain: "CryptomatorVault", code: 404, userInfo: [NSLocalizedDescriptionKey: "Encrypted file \(encryptedName) not found."])
    }

    static let headerSize: Int64 = 68
    static let plaintextChunkSize: Int64 = 32768
    static let ciphertextChunkSize: Int64 = 12 + 32768 + 16

    func decryptFullFile(driveFile: DriveAuthManager.DriveFile, drive: DriveAuthManager = .shared) async throws -> Data {
        let encrypted = try await drive.downloadBytes(fileID: driveFile.id)
        return try decryptStreamBytes(encrypted: encrypted, startChunkIndex: 0)
    }

    func plaintextSize(for driveFile: DriveAuthManager.DriveFile) throws -> Int64 {
        let totalCipherSize = driveFile.byteSize
        guard totalCipherSize >= Self.headerSize else {
            throw NSError(domain: "CryptomatorVault", code: 500, userInfo: [NSLocalizedDescriptionKey: "Corrupt .c9r file (too small)."])
        }
        let bodyCipherSize = totalCipherSize - Self.headerSize
        let fullChunks = bodyCipherSize / Self.ciphertextChunkSize
        let remainderCipher = bodyCipherSize % Self.ciphertextChunkSize
        return fullChunks * Self.plaintextChunkSize + max(0, remainderCipher - 28)
    }

    private func storeCachedChunks(fileID: String, startChunk: Int64, chunks: [Data]) {
        guard !chunks.isEmpty else { return }
        cacheLock.lock()
        for (i, chunk) in chunks.enumerated() {
            let key = ChunkCacheKey(fileID: fileID, chunkIndex: startChunk + Int64(i))
            if chunkCache[key] == nil {
                chunkCacheOrder.append(key)
            }
            chunkCache[key] = chunk
        }
        while chunkCacheOrder.count > maxCachedChunks {
            let evicted = chunkCacheOrder.removeFirst()
            chunkCache.removeValue(forKey: evicted)
        }
        cacheLock.unlock()
    }

    private func readCachedChunks(fileID: String, range: ClosedRange<Int64>) -> [Data]? {
        var out: [Data] = []
        out.reserveCapacity(Int(range.upperBound - range.lowerBound + 1))
        cacheLock.lock()
        defer { cacheLock.unlock() }
        for idx in range {
            guard let data = chunkCache[ChunkCacheKey(fileID: fileID, chunkIndex: idx)] else {
                return nil
            }
            out.append(data)
        }
        return out
    }

    func prewarmHeaderAndHead(driveFile: DriveAuthManager.DriveFile, drive: DriveAuthManager = .shared) async {
        guard let totalPlain = try? plaintextSize(for: driveFile), totalPlain > 0 else { return }
        let headEnd = min(totalPlain - 1, Int64(8) * Self.plaintextChunkSize - 1)
        _ = try? await decryptByteRange(driveFile: driveFile, requestedRange: 0...headEnd, drive: drive)
        // Also prewarm the last 64 KiB tail for MP4 files with moov atoms at EOF.
        let tailStart = max(0, totalPlain - Int64(2) * Self.plaintextChunkSize)
        if tailStart > headEnd {
            _ = try? await decryptByteRange(driveFile: driveFile, requestedRange: tailStart...(totalPlain - 1), drive: drive)
        }
    }

    private func triggerReadAhead(
        driveFile: DriveAuthManager.DriveFile,
        nextChunk: Int64,
        totalChunks: Int64,
        headerNonce: Data,
        contentKey: SymmetricKey,
        drive: DriveAuthManager
    ) {
        guard nextChunk < totalChunks else { return }
        let prefetchEnd = min(totalChunks - 1, nextChunk + 63) // up to 2 MiB ahead
        let anchorKey = ChunkCacheKey(fileID: driveFile.id, chunkIndex: nextChunk)
        cacheLock.lock()
        let alreadyHave = chunkCache[anchorKey] != nil || inFlightPrefetches.contains(anchorKey)
        if !alreadyHave { inFlightPrefetches.insert(anchorKey) }
        cacheLock.unlock()
        guard !alreadyHave else { return }

        let totalCipherSize = driveFile.byteSize
        Task.detached(priority: .utility) { [weak self] in
            guard let self = self else { return }
            defer {
                self.cacheLock.lock()
                self.inFlightPrefetches.remove(anchorKey)
                self.cacheLock.unlock()
            }
            let cStart = Self.headerSize + nextChunk * Self.ciphertextChunkSize
            let cEnd = min(totalCipherSize - 1, Self.headerSize + (prefetchEnd + 1) * Self.ciphertextChunkSize - 1)
            guard cStart <= cEnd else { return }
            guard let cipherSlice = try? await drive.downloadBytes(fileID: driveFile.id, byteRange: cStart...cEnd),
                  let decoded = try? self.decryptChunkList(
                    cipherBody: cipherSlice,
                    headerNonce: headerNonce,
                    contentKey: contentKey,
                    startChunkIndex: UInt64(nextChunk)
                  ) else { return }
            self.storeCachedChunks(fileID: driveFile.id, startChunk: nextChunk, chunks: decoded)
        }
    }

    func decryptByteRange(
        driveFile: DriveAuthManager.DriveFile,
        requestedRange: ClosedRange<Int64>,
        drive: DriveAuthManager = .shared
    ) async throws -> (data: Data, totalPlaintextSize: Int64, actualRange: ClosedRange<Int64>) {
        let totalCipherSize = driveFile.byteSize
        let totalPlainSize = try plaintextSize(for: driveFile)
        guard totalPlainSize > 0 else {
            return (Data(), 0, 0...0)
        }

        let clampedStart = max(0, min(requestedRange.lowerBound, totalPlainSize - 1))
        let clampedEnd = max(clampedStart, min(requestedRange.upperBound, totalPlainSize - 1))
        let totalChunks = (totalPlainSize + Self.plaintextChunkSize - 1) / Self.plaintextChunkSize
        let firstChunk = clampedStart / Self.plaintextChunkSize
        let lastChunk = clampedEnd / Self.plaintextChunkSize
        let sliceOffset = Int(clampedStart - firstChunk * Self.plaintextChunkSize)
        let sliceLen = Int(clampedEnd - clampedStart + 1)

        cacheLock.lock()
        let cachedHeader = headerCache[driveFile.id]
        cacheLock.unlock()

        if let hitChunks = readCachedChunks(fileID: driveFile.id, range: firstChunk...lastChunk) {
            var plain = Data()
            plain.reserveCapacity(hitChunks.reduce(0) { $0 + $1.count })
            for c in hitChunks { plain.append(c) }
            if let hdr = cachedHeader, sliceLen >= 32768 {
                triggerReadAhead(
                    driveFile: driveFile,
                    nextChunk: lastChunk + 1,
                    totalChunks: totalChunks,
                    headerNonce: hdr.nonce,
                    contentKey: hdr.key,
                    drive: drive
                )
            }
            guard sliceOffset >= 0, sliceOffset + sliceLen <= plain.count else {
                throw NSError(domain: "CryptomatorVault", code: 502, userInfo: [NSLocalizedDescriptionKey: "Decrypted slice shorter than requested (stale cached file size)."])
            }
            let out = plain.subdata(in: sliceOffset..<(sliceOffset + sliceLen))
            return (out, totalPlainSize, clampedStart...clampedEnd)
        }

        let headerNonce: Data
        let contentKey: SymmetricKey
        let fetchedChunks: [Data]
        let fetchedStartChunk = firstChunk

        if let cachedHeader = cachedHeader {
            headerNonce = cachedHeader.nonce
            contentKey = cachedHeader.key
            // Widen tiny probes (e.g. bytes=0-1) to 8 chunks (256 KiB) so subsequent startup reads hit RAM.
            let minSpan: Int64 = (lastChunk - firstChunk < 7) ? 7 : 0
            let fetchLastChunk = min(totalChunks - 1, max(lastChunk, firstChunk + minSpan))
            let cipherOffsetStart = Self.headerSize + firstChunk * Self.ciphertextChunkSize
            let cipherOffsetEnd = min(totalCipherSize - 1, Self.headerSize + (fetchLastChunk + 1) * Self.ciphertextChunkSize - 1)
            let cipherSlice = try await drive.downloadBytes(fileID: driveFile.id, byteRange: cipherOffsetStart...cipherOffsetEnd)
            fetchedChunks = try decryptChunkList(
                cipherBody: cipherSlice,
                headerNonce: headerNonce,
                contentKey: contentKey,
                startChunkIndex: UInt64(firstChunk)
            )
        } else if firstChunk == 0 {
            // Single-RTT cold start: fetch 68-byte header + initial 256 KiB (8 chunks) in one Range GET.
            let fetchLastChunk = min(totalChunks - 1, max(lastChunk, 7))
            let cipherOffsetEnd = min(totalCipherSize - 1, Self.headerSize + (fetchLastChunk + 1) * Self.ciphertextChunkSize - 1)
            let combined = try await drive.downloadBytes(fileID: driveFile.id, byteRange: 0...cipherOffsetEnd)
            let headerData = Data(combined.prefix(Int(Self.headerSize)))
            let key = try decryptHeaderContentKey(headerData: headerData)
            let nonce = Data(headerData.prefix(12))
            headerNonce = nonce
            contentKey = key
            cacheLock.lock()
            headerCache[driveFile.id] = (nonce, key)
            cacheLock.unlock()
            fetchedChunks = try decryptChunkList(
                cipherBody: combined.dropFirst(Int(Self.headerSize)),
                headerNonce: headerNonce,
                contentKey: contentKey,
                startChunkIndex: 0
            )
        } else {
            // Parallel cold seek (e.g. moov atom at tail): fetch header and requested range concurrently.
            let cipherOffsetStart = Self.headerSize + firstChunk * Self.ciphertextChunkSize
            let cipherOffsetEnd = min(totalCipherSize - 1, Self.headerSize + (lastChunk + 1) * Self.ciphertextChunkSize - 1)
            async let headerTask = drive.downloadBytes(fileID: driveFile.id, byteRange: 0...(Self.headerSize - 1))
            async let sliceTask = drive.downloadBytes(fileID: driveFile.id, byteRange: cipherOffsetStart...cipherOffsetEnd)
            let (headerData, cipherSlice) = try await (headerTask, sliceTask)
            let key = try decryptHeaderContentKey(headerData: headerData)
            let nonce = Data(headerData.prefix(12))
            headerNonce = nonce
            contentKey = key
            cacheLock.lock()
            headerCache[driveFile.id] = (nonce, key)
            cacheLock.unlock()
            fetchedChunks = try decryptChunkList(
                cipherBody: cipherSlice,
                headerNonce: headerNonce,
                contentKey: contentKey,
                startChunkIndex: UInt64(firstChunk)
            )
        }

        storeCachedChunks(fileID: driveFile.id, startChunk: fetchedStartChunk, chunks: fetchedChunks)

        let neededCount = Int(lastChunk - firstChunk + 1)
        let isLastFileChunk = lastChunk >= totalChunks - 1
        if fetchedChunks.count < neededCount && !isLastFileChunk {
            throw NSError(domain: "CryptomatorVault", code: 502, userInfo: [NSLocalizedDescriptionKey: "Incomplete encrypted chunk slice (\(fetchedChunks.count)/\(neededCount))."])
        }
        var plain = Data()
        plain.reserveCapacity(neededCount * Int(Self.plaintextChunkSize))
        for i in 0..<min(neededCount, fetchedChunks.count) {
            plain.append(fetchedChunks[i])
        }

        if sliceLen >= 32768 {
            triggerReadAhead(
                driveFile: driveFile,
                nextChunk: lastChunk + 1,
                totalChunks: totalChunks,
                headerNonce: headerNonce,
                contentKey: contentKey,
                drive: drive
            )
        }

        guard sliceOffset >= 0, sliceOffset + sliceLen <= plain.count else {
            throw NSError(domain: "CryptomatorVault", code: 502, userInfo: [NSLocalizedDescriptionKey: "Decrypted slice shorter than requested (stale cached file size)."])
        }
        let out = plain.subdata(in: sliceOffset..<(sliceOffset + sliceLen))
        return (out, totalPlainSize, clampedStart...clampedEnd)
    }

    private func decryptHeaderContentKey(headerData: Data) throws -> SymmetricKey {
        let hdr = Data(headerData)
        cacheLock.lock()
        let enc = self.encKey
        cacheLock.unlock()
        guard let enc = enc, hdr.count >= Int(Self.headerSize) else {
            throw NSError(domain: "CryptomatorVault", code: 401, userInfo: [NSLocalizedDescriptionKey: "Vault locked or invalid header."])
        }
        let nonce = try AES.GCM.Nonce(data: hdr.prefix(12))
        let ciphertext = hdr.subdata(in: 12..<52)
        let tag = hdr.subdata(in: 52..<68)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let plainHeader = try AES.GCM.open(box, using: SymmetricKey(data: enc))
        return SymmetricKey(data: Data(plainHeader).subdata(in: 8..<40))
    }

    private func decryptStreamBytes(encrypted: Data, startChunkIndex: UInt64) throws -> Data {
        let header = encrypted.prefix(Int(Self.headerSize))
        let contentKey = try decryptHeaderContentKey(headerData: header)
        return try decryptChunks(
            cipherBody: encrypted.dropFirst(Int(Self.headerSize)),
            headerNonce: header.prefix(12),
            contentKey: contentKey,
            startChunkIndex: startChunkIndex
        )
    }

    private func decryptChunkList(cipherBody: Data, headerNonce: Data, contentKey: SymmetricKey, startChunkIndex: UInt64) throws -> [Data] {
        var chunks: [Data] = []
        chunks.reserveCapacity((cipherBody.count / Int(Self.ciphertextChunkSize)) + 1)
        var offset = cipherBody.startIndex
        var chunkIdx = startChunkIndex
        while offset < cipherBody.endIndex {
            let remaining = cipherBody.distance(from: offset, to: cipherBody.endIndex)
            if remaining <= 28 {
                throw NSError(domain: "CryptomatorVault", code: 502, userInfo: [NSLocalizedDescriptionKey: "Truncated encrypted chunk (\(remaining) bytes)."])
            }
            let take = min(remaining, Int(Self.ciphertextChunkSize))
            let chunk = cipherBody[offset..<cipherBody.index(offset, offsetBy: take)]
            let nonceBytes = chunk.prefix(12)
            let tagBytes = chunk.suffix(16)
            let payloadBytes = chunk.dropFirst(12).dropLast(16)

            var aad = Data(count: 8)
            var beIdx = chunkIdx.bigEndian
            withUnsafeBytes(of: &beIdx) { aad.replaceSubrange(0..<8, with: $0) }
            aad.append(headerNonce)

            let nonce = try AES.GCM.Nonce(data: nonceBytes)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: payloadBytes, tag: tagBytes)
            let plain = try AES.GCM.open(box, using: contentKey, authenticating: aad)
            chunks.append(plain)

            offset = cipherBody.index(offset, offsetBy: take)
            chunkIdx += 1
        }
        return chunks
    }

    private func decryptChunks(cipherBody: Data, headerNonce: Data, contentKey: SymmetricKey, startChunkIndex: UInt64) throws -> Data {
        let chunks = try decryptChunkList(
            cipherBody: cipherBody,
            headerNonce: headerNonce,
            contentKey: contentKey,
            startChunkIndex: startChunkIndex
        )
        var out = Data()
        out.reserveCapacity(chunks.reduce(0) { $0 + $1.count })
        for chunk in chunks { out.append(chunk) }
        return out
    }

    private func shortenIfNeeded(_ encryptedName: String) -> String {
        guard encryptedName.count > 220 else { return encryptedName }
        let digest = Insecure.SHA1.hash(data: Data(encryptedName.utf8))
        let b64 = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        return b64 + ".c9s"
    }

    private func encryptName(_ plaintextName: String, dirID: String) throws -> String {
        cacheLock.lock()
        let enc = self.encKey
        let mac = self.macKey
        cacheLock.unlock()
        guard let enc = enc, let mac = mac else {
            throw NSError(domain: "CryptomatorVault", code: 401, userInfo: [NSLocalizedDescriptionKey: "Vault locked."])
        }
        let nfcName = plaintextName.precomposedStringWithCanonicalMapping
        let siv = try AESSIV.encrypt(plaintext: Data(nfcName.utf8), ad: [Data(dirID.utf8)], encKey: enc, macKey: mac)
        return siv.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    private static func unwrapMasterkey(jsonData: Data, password: String) throws -> (Data, Data) {
        guard let obj = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let saltB64 = obj["scryptSalt"] as? String,
              let salt = Data(base64Encoded: saltB64),
              let costParam = obj["scryptCostParam"] as? Int,
              let blockSize = obj["scryptBlockSize"] as? Int,
              let primaryB64 = obj["primaryMasterKey"] as? String,
              let wrappedEnc = Data(base64Encoded: primaryB64),
              let hmacB64 = obj["hmacMasterKey"] as? String,
              let wrappedMac = Data(base64Encoded: hmacB64) else {
            throw NSError(domain: "CryptomatorVault", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid masterkey.cryptomator format."])
        }
        let kek = try ScryptKDF.derive(password: Data(password.utf8), salt: salt, n: costParam, r: blockSize, p: 1, dkLen: 32)
        let encKey = try AESKeyWrap.unwrap(wrapped: wrappedEnc, kek: kek)
        let macKey = try AESKeyWrap.unwrap(wrapped: wrappedMac, kek: kek)
        return (encKey, macKey)
    }

    private func saveMasterKey(_ data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: masterAccount,
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private func readMasterKey() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: masterAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private func deleteMasterKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: masterAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func base32Encode(_ data: Data) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var out = ""
        var buffer = 0
        var bitsLeft = 0
        for byte in data {
            buffer = (buffer << 8) | Int(byte)
            bitsLeft += 8
            while bitsLeft >= 5 {
                bitsLeft -= 5
                out.append(alphabet[(buffer >> bitsLeft) & 0x1F])
            }
        }
        if bitsLeft > 0 {
            out.append(alphabet[(buffer << (5 - bitsLeft)) & 0x1F])
        }
        return out
    }
}

enum AESKeyWrap {
    static func unwrap(wrapped: Data, kek: Data) throws -> Data {
        let wrappedBytes = Data(wrapped)
        guard wrappedBytes.count >= 24, wrappedBytes.count % 8 == 0 else {
            throw NSError(domain: "AESKeyWrap", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid wrapped key length."])
        }
        let n = (wrappedBytes.count / 8) - 1
        var a = [UInt8](wrappedBytes.prefix(8))
        var r: [[UInt8]] = (0..<n).map { i in
            let start = (i + 1) * 8
            return [UInt8](wrappedBytes[start..<(start + 8)])
        }
        for j in stride(from: 5, through: 0, by: -1) {
            for i in stride(from: n, through: 1, by: -1) {
                let t = UInt64(n * j + i)
                var aXor = a
                for b in 0..<8 { aXor[b] ^= UInt8((t >> ((7 - b) * 8)) & 0xFF) }
                var block = aXor
                block.append(contentsOf: r[i - 1])
                let dec = try aesECBDecrypt(block: Data(block), key: kek)
                a = [UInt8](dec.prefix(8))
                r[i - 1] = [UInt8](dec.suffix(8))
            }
        }
        guard a == [0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6, 0xA6] else {
            throw NSError(domain: "AESKeyWrap", code: 2, userInfo: [NSLocalizedDescriptionKey: "Incorrect Cryptomator vault password."])
        }
        var result = Data()
        for chunk in r { result.append(contentsOf: chunk) }
        return result
    }

    static func aesECBDecrypt(block: Data, key: Data) throws -> Data {
        var out = Data(count: block.count)
        var numBytes = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            block.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress, key.count, nil, inPtr.baseAddress, block.count, outPtr.baseAddress, block.count, &numBytes)
                }
            }
        }
        guard status == kCCSuccess else { throw NSError(domain: "AESKeyWrap", code: Int(status)) }
        return out.prefix(numBytes)
    }

    static func aesECBEncrypt(block: Data, key: Data) throws -> Data {
        var out = Data(count: block.count)
        var numBytes = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            block.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            keyPtr.baseAddress, key.count, nil, inPtr.baseAddress, block.count, outPtr.baseAddress, block.count, &numBytes)
                }
            }
        }
        guard status == kCCSuccess else { throw NSError(domain: "AESKeyWrap", code: Int(status)) }
        return out.prefix(numBytes)
    }
}

enum AESSIV {
    static func encrypt(plaintext: Data, ad: [Data], encKey: Data, macKey: Data) throws -> Data {
        let v = try s2v(strings: ad + [plaintext], key: macKey)
        var ctrIV = [UInt8](v)
        ctrIV[8] &= 0x7F
        ctrIV[12] &= 0x7F
        let ciphertext = try aesCTR(input: plaintext, key: encKey, iv: Data(ctrIV))
        var out = Data(v)
        out.append(ciphertext)
        return out
    }

    private static func s2v(strings: [Data], key: Data) throws -> Data {
        var d = try cmac(Data(repeating: 0, count: 16), key: key)
        for s in strings.dropLast() { d = xor16(dbl(d), try cmac(s, key: key)) }
        let sn = strings.last ?? Data()
        let t: Data
        if sn.count >= 16 {
            var xored = Data(sn)
            let d0 = Data(d)
            let offset = xored.count - 16
            for i in 0..<16 { xored[offset + i] ^= d0[i] }
            t = xored
        } else {
            var padded = sn
            padded.append(0x80)
            while padded.count < 16 { padded.append(0x00) }
            t = xor16(dbl(d), padded)
        }
        return try cmac(t, key: key)
    }

    private static func cmac(_ msg: Data, key: Data) throws -> Data {
        let m = Data(msg)
        let l = try AESKeyWrap.aesECBEncrypt(block: Data(repeating: 0, count: 16), key: key)
        let k1 = dbl(l)
        let k2 = dbl(k1)
        let n = max(1, (m.count + 15) / 16)
        let complete = (m.count > 0) && (m.count % 16 == 0)
        var lastBlock = Data()
        if complete {
            lastBlock = xor16(Data(m.suffix(16)), k1)
        } else {
            var rem = Data(m.dropFirst((n - 1) * 16))
            rem.append(0x80)
            while rem.count < 16 { rem.append(0x00) }
            lastBlock = xor16(rem, k2)
        }
        var x = Data(repeating: 0, count: 16)
        for i in 0..<(n - 1) {
            let block = Data(m[(i * 16)..<((i + 1) * 16)])
            x = try AESKeyWrap.aesECBEncrypt(block: xor16(x, block), key: key)
        }
        return try AESKeyWrap.aesECBEncrypt(block: xor16(x, lastBlock), key: key)
    }

    private static func dbl(_ b: Data) -> Data {
        let bytes = [UInt8](b)
        var out = [UInt8](repeating: 0, count: 16)
        var carry: UInt8 = 0
        for i in stride(from: 15, through: 0, by: -1) {
            let v = bytes[i]
            out[i] = (v << 1) | carry
            carry = (v & 0x80) != 0 ? 1 : 0
        }
        if carry != 0 { out[15] ^= 0x87 }
        return Data(out)
    }

    private static func xor16(_ a: Data, _ b: Data) -> Data {
        let a0 = Data(a), b0 = Data(b)
        return Data((0..<16).map { a0[$0] ^ b0[$0] })
    }

    private static func aesCTR(input: Data, key: Data, iv: Data) throws -> Data {
        if input.isEmpty { return Data() }
        var cryptor: CCCryptorRef?
        let st = key.withUnsafeBytes { kPtr in
            iv.withUnsafeBytes { ivPtr in
                CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                        CCPadding(ccNoPadding), ivPtr.baseAddress, kPtr.baseAddress, key.count,
                                        nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            }
        }
        guard st == kCCSuccess, let ref = cryptor else { throw NSError(domain: "AESSIV", code: Int(st)) }
        defer { CCCryptorRelease(ref) }
        var out = Data(count: input.count)
        var moved = 0
        let up = out.withUnsafeMutableBytes { outPtr in
            input.withUnsafeBytes { inPtr in
                CCCryptorUpdate(ref, inPtr.baseAddress, input.count, outPtr.baseAddress, input.count, &moved)
            }
        }
        guard up == kCCSuccess else { throw NSError(domain: "AESSIV", code: Int(up)) }
        return out.prefix(moved)
    }
}

enum ScryptKDF {
    static func derive(password: Data, salt: Data, n: Int, r: Int, p: Int, dkLen: Int) throws -> Data {
        let blockSize = 128 * r
        var b = try pbkdf2(password: password, salt: salt, iterations: 1, dkLen: p * blockSize)
        for i in 0..<p {
            let start = i * blockSize
            let slice = Data(b[start..<(start + blockSize)])
            let mixed = roMix(block: slice, r: r, n: n)
            b.replaceSubrange(start..<(start + blockSize), with: mixed)
        }
        return try pbkdf2(password: password, salt: b, iterations: 1, dkLen: dkLen)
    }

    private static func pbkdf2(password: Data, salt: Data, iterations: UInt32, dkLen: Int) throws -> Data {
        var out = Data(count: dkLen)
        let status = out.withUnsafeMutableBytes { outPtr in
            password.withUnsafeBytes { passPtr in
                salt.withUnsafeBytes { saltPtr in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passPtr.baseAddress?.assumingMemoryBound(to: Int8.self), password.count,
                                         saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self), salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                                         outPtr.baseAddress?.assumingMemoryBound(to: UInt8.self), dkLen)
                }
            }
        }
        guard status == kCCSuccess else { throw NSError(domain: "ScryptKDF", code: Int(status)) }
        return out
    }

    private static func roMix(block: Data, r: Int, n: Int) -> Data {
        let wordsCount = 32 * r
        var x = [UInt32](repeating: 0, count: wordsCount)
        block.withUnsafeBytes { ptr in
            let u32 = ptr.bindMemory(to: UInt32.self)
            for i in 0..<wordsCount { x[i] = UInt32(littleEndian: u32[i]) }
        }
        var v = [[UInt32]]()
        v.reserveCapacity(n)
        for _ in 0..<n { v.append(x); blockMix(&x, r: r) }
        for _ in 0..<n {
            let j = Int(x[(2 * r - 1) * 16] & UInt32(n - 1))
            for k in 0..<wordsCount { x[k] ^= v[j][k] }
            blockMix(&x, r: r)
        }
        var out = Data(count: wordsCount * 4)
        out.withUnsafeMutableBytes { ptr in
            let u32 = ptr.bindMemory(to: UInt32.self)
            for i in 0..<wordsCount { u32[i] = x[i].littleEndian }
        }
        return out
    }

    private static func blockMix(_ b: inout [UInt32], r: Int) {
        var x = Array(b[((2 * r - 1) * 16)..<(2 * r * 16)])
        var y = [UInt32](repeating: 0, count: b.count)
        for i in 0..<(2 * r) {
            for k in 0..<16 { x[k] ^= b[i * 16 + k] }
            salsa20_8(&x)
            let destIdx = (i % 2 == 0) ? (i / 2) : (r + i / 2)
            y.replaceSubrange((destIdx * 16)..<((destIdx + 1) * 16), with: x)
        }
        b = y
    }

    private static func salsa20_8(_ b: inout [UInt32]) {
        var x = b
        @inline(__always) func rotl(_ v: UInt32, _ c: UInt32) -> UInt32 { (v << c) | (v >> (32 - c)) }
        for _ in 0..<4 {
            x[ 4] ^= rotl(x[ 0] &+ x[12],  7); x[ 8] ^= rotl(x[ 4] &+ x[ 0],  9)
            x[12] ^= rotl(x[ 8] &+ x[ 4], 13); x[ 0] ^= rotl(x[12] &+ x[ 8], 18)
            x[ 9] ^= rotl(x[ 5] &+ x[ 1],  7); x[13] ^= rotl(x[ 9] &+ x[ 5],  9)
            x[ 1] ^= rotl(x[13] &+ x[ 9], 13); x[ 5] ^= rotl(x[ 1] &+ x[13], 18)
            x[14] ^= rotl(x[10] &+ x[ 6],  7); x[ 2] ^= rotl(x[14] &+ x[10],  9)
            x[ 6] ^= rotl(x[ 2] &+ x[14], 13); x[10] ^= rotl(x[ 6] &+ x[ 2], 18)
            x[ 3] ^= rotl(x[15] &+ x[11],  7); x[ 7] ^= rotl(x[ 3] &+ x[15],  9)
            x[11] ^= rotl(x[ 7] &+ x[ 3], 13); x[15] ^= rotl(x[11] &+ x[ 7], 18)
            x[ 1] ^= rotl(x[ 0] &+ x[ 3],  7); x[ 2] ^= rotl(x[ 1] &+ x[ 0],  9)
            x[ 3] ^= rotl(x[ 2] &+ x[ 1], 13); x[ 0] ^= rotl(x[ 3] &+ x[ 2], 18)
            x[ 6] ^= rotl(x[ 5] &+ x[ 4],  7); x[ 7] ^= rotl(x[ 6] &+ x[ 5],  9)
            x[ 4] ^= rotl(x[ 7] &+ x[ 6], 13); x[ 5] ^= rotl(x[ 4] &+ x[ 7], 18)
            x[11] ^= rotl(x[10] &+ x[ 9],  7); x[ 8] ^= rotl(x[11] &+ x[10],  9)
            x[ 9] ^= rotl(x[ 8] &+ x[11], 13); x[10] ^= rotl(x[ 9] &+ x[ 8], 18)
            x[12] ^= rotl(x[15] &+ x[14],  7); x[13] ^= rotl(x[12] &+ x[15],  9)
            x[14] ^= rotl(x[13] &+ x[12], 13); x[15] ^= rotl(x[14] &+ x[13], 18)
        }
        for i in 0..<16 { b[i] = b[i] &+ x[i] }
    }
}
