import Foundation
import AppIntents
import UIKit

enum VFQueuePriority: String, AppEnum {
    case now
    case later

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "Priority"
    }

    static var caseDisplayRepresentations: [VFQueuePriority: DisplayRepresentation] {
        [
            .now: "Queue Now",
            .later: "Queue Later",
        ]
    }
}

private enum VFIntentHelpers {
    static let defaultServerURL = "http://100.66.41.6:8766"

    static func configuredServerOrigin() -> String? {
        let raw = UserDefaults.standard.string(forKey: "serverURL") ?? defaultServerURL
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        if !cleaned.contains("://") { cleaned = "http://" + cleaned }
        guard let base = URL(string: cleaned), let scheme = base.scheme, let host = base.host else {
            return nil
        }
        return base.port != nil ? "\(scheme)://\(host):\(base.port!)" : "\(scheme)://\(host)"
    }

    static func effectiveToken() -> String {
        let manual = (UserDefaults.standard.string(forKey: "manualFinderToken") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty { return manual }
        return (UserDefaults.standard.string(forKey: "capturedFinderToken") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func extractFirstHTTPURL(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = detector.firstMatch(in: trimmed, options: [], range: range),
               let url = match.url,
               let scheme = url.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                return url.absoluteString
            }
        }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url.absoluteString
        }
        return nil
    }
}

struct QueueLinkToVideoFinderIntent: AppIntent {
    static var title: LocalizedStringResource { "Queue Link to Video Finder" }
    static var description: IntentDescription {
        IntentDescription("Send a URL (or your current clipboard link) straight to Video Finder's Importer queue.")
    }
    static var openAppWhenRun: Bool { false }

    @Parameter(title: "URL", description: "Leave empty to use the link currently on your clipboard.")
    var url: String?

    @Parameter(title: "Priority", default: .now)
    var priority: VFQueuePriority

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let candidate: String
        if let provided = url?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            candidate = provided
        } else {
            candidate = await MainActor.run {
                UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string ?? ""
            }
        }

        guard let targetLink = VFIntentHelpers.extractFirstHTTPURL(from: candidate) else {
            return .result(dialog: "No valid http(s) link found in the parameter or clipboard.")
        }
        guard let origin = VFIntentHelpers.configuredServerOrigin(),
              let endpoint = URL(string: "\(origin)/api/importer/enqueue") else {
            return .result(dialog: "Set your Video Finder server URL in VF Client Settings first.")
        }

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        let token = VFIntentHelpers.effectiveToken()
        if !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-Finder-Token")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "url": targetLink,
            "priority": priority.rawValue,
        ])

        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return .result(dialog: "Queued in Video Finder (\(priority.rawValue)).")
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return .result(dialog: "Video Finder rejected the link (HTTP \(code)).")
        } catch {
            return .result(dialog: "Could not reach Video Finder server. Check Tailscale.")
        }
    }
}

struct BookmarkURLToVideoFinderIntent: AppIntent {
    static var title: LocalizedStringResource { "Bookmark Link in Video Finder" }
    static var description: IntentDescription {
        IntentDescription("Save a URL (or your current clipboard link) to Video Finder Bookmarks and auto-sort it.")
    }
    static var openAppWhenRun: Bool { false }

    @Parameter(title: "URL", description: "Leave empty to use the link currently on your clipboard.")
    var url: String?

    @Parameter(title: "Title", description: "Optional title for auto-sorting.")
    var title: String?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let candidate: String
        if let provided = url?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            candidate = provided
        } else {
            candidate = await MainActor.run {
                UIPasteboard.general.url?.absoluteString ?? UIPasteboard.general.string ?? ""
            }
        }

        guard let targetLink = VFIntentHelpers.extractFirstHTTPURL(from: candidate) else {
            return .result(dialog: "No valid http(s) link found in the parameter or clipboard.")
        }
        guard let origin = VFIntentHelpers.configuredServerOrigin(),
              let endpoint = URL(string: "\(origin)/api/bookmarks") else {
            return .result(dialog: "Set your Video Finder server URL in VF Client Settings first.")
        }

        let cleanTitle = (title ?? "")
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let importText = (!cleanTitle.isEmpty && !cleanTitle.lowercased().hasPrefix("http"))
            ? "\(String(cleanTitle.prefix(200))) \(targetLink)"
            : targetLink

        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(origin, forHTTPHeaderField: "Origin")
        let token = VFIntentHelpers.effectiveToken()
        if !token.isEmpty {
            req.setValue(token, forHTTPHeaderField: "X-Finder-Token")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "action": "import",
            "text": importText,
        ])

        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return .result(dialog: "Bookmarked & auto-sorted in Video Finder.")
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return .result(dialog: "Video Finder rejected the bookmark (HTTP \(code)).")
        } catch {
            return .result(dialog: "Could not reach Video Finder server. Check Tailscale.")
        }
    }
}

struct SyncAutoOfflinePackIntent: AppIntent {
    static var title: LocalizedStringResource { "Sync Auto-Offline Pack" }
    static var description: IntentDescription {
        IntentDescription("Download your Smart Auto-Offline Pack from your Video Finder server.")
    }
    static var openAppWhenRun: Bool { false }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let defaults = UserDefaults.standard
        let serverURL = defaults.string(forKey: "serverURL") ?? VFIntentHelpers.defaultServerURL
        let token = VFIntentHelpers.effectiveToken()
        let source = defaults.string(forKey: "vfAutoOfflineSource") ?? "favourites"
        let savedMax = defaults.integer(forKey: "vfAutoOfflineMaxCount")
        let maxCount = savedMax > 0 ? savedMax : 5
        let savedGB = defaults.double(forKey: "vfAutoOfflineMaxGB")
        let maxGB = savedGB > 0 ? savedGB : 3.0

        let summary = await OfflineVideoManager.shared.syncAutoOfflinePackAsync(
            serverURL: serverURL,
            token: token,
            source: source,
            maxCount: maxCount,
            maxGB: maxGB,
            silentOnFailure: false
        )
        return .result(dialog: "\(summary)")
    }
}

@available(iOS 17.0, *)
struct VFAppShortcuts: AppShortcutsProvider {
    @AppShortcutsBuilder
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: QueueLinkToVideoFinderIntent(),
            phrases: [
                "Queue clipboard link in \(.applicationName)",
                "Send link to \(.applicationName)",
            ],
            shortTitle: "Queue Clipboard Link",
            systemImageName: "arrow.down.circle.fill"
        )
        AppShortcut(
            intent: SyncAutoOfflinePackIntent(),
            phrases: [
                "Sync offline videos in \(.applicationName)",
                "Sync auto offline pack in \(.applicationName)",
            ],
            shortTitle: "Sync Auto-Offline Pack",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: BookmarkURLToVideoFinderIntent(),
            phrases: [
                "Bookmark clipboard link in \(.applicationName)",
                "Save bookmark in \(.applicationName)",
            ],
            shortTitle: "Bookmark Link",
            systemImageName: "bookmark.fill"
        )
    }
}