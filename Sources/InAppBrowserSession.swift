import Foundation
import SwiftUI
import UIKit
import WebKit

struct InAppBrowserHistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    var url: String
    var title: String
    var visitedAt: Date

    init(id: UUID = UUID(), url: String, title: String = "", visitedAt: Date = Date()) {
        self.id = id
        self.url = url
        self.title = title
        self.visitedAt = visitedAt
    }
}

struct InAppBrowserTabRecord: Identifiable, Codable, Equatable {
    let id: UUID
    var url: String
    var title: String
    var isDesktopMode: Bool
    var updatedAt: Date
    var interactionStateBase64: String?

    init(
        id: UUID = UUID(),
        url: String,
        title: String = "",
        isDesktopMode: Bool = UIDevice.current.userInterfaceIdiom == .pad,
        updatedAt: Date = Date(),
        interactionStateBase64: String? = nil
    ) {
        self.id = id
        self.url = url
        self.title = title
        self.isDesktopMode = isDesktopMode
        self.updatedAt = updatedAt
        self.interactionStateBase64 = interactionStateBase64
    }
}

struct InAppBrowserPersistedState: Codable {
    var tabs: [InAppBrowserTabRecord]
    var activeTabID: UUID?
    var history: [InAppBrowserHistoryEntry]
}

final class InAppBrowserSessionManager: ObservableObject {
    static let shared = InAppBrowserSessionManager()
    static let defaultHomeURL = URL(string: "https://duckduckgo.com/")!

    @Published private(set) var tabs: [InAppBrowserTabRecord] = []
    @Published var activeTabID: UUID? = nil
    @Published private(set) var history: [InAppBrowserHistoryEntry] = []
    @Published private(set) var activeStoreRef: InAppBrowserStore? = nil

    private let maxTabs = 24
    private let maxHistory = 300
    private let maxLiveStores = 6
    private let maxInteractionStateBytes = 256 * 1024

    private var liveStores: [UUID: InAppBrowserStore] = [:]
    private var liveOrder: [UUID] = []
    private var cachedMatchFirefoxUA: Bool = false
    private var cachedProtectedHosts: [String] = []
    private var persistWorkItem: DispatchWorkItem?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private let stateURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("InAppBrowser", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.stateURL = dir.appendingPathComponent("state.json")
        loadFromDisk()

        let nc = NotificationCenter.default
        let saveHandler: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.async {
                self?.snapshotAllLiveTabs(pauseMedia: false)
                self?.persistNow()
            }
        }
        lifecycleObservers = [
            nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main, using: saveHandler),
            nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: saveHandler),
            nc.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main, using: saveHandler),
        ]
    }

    deinit {
        for obs in lifecycleObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        lifecycleObservers.removeAll()
    }

    static func isAllowedWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        return !(url.host ?? "").isEmpty
    }

    static func normalizedURLKey(_ url: URL) -> String {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        comps.fragment = nil
        return comps.string ?? url.absoluteString
    }

    static func displayHost(for urlString: String) -> String {
        guard let u = URL(string: urlString), let host = u.host, !host.isEmpty else {
            return urlString
        }
        return host.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
    }

    var activeTabRecord: InAppBrowserTabRecord? {
        if let aid = activeTabID, let match = tabs.first(where: { $0.id == aid }) {
            return match
        }
        return tabs.first
    }

    @discardableResult
    func prepareForPresentation(
        item: InAppBrowserItem,
        matchFirefoxUA: Bool,
        protectedHosts: [String]
    ) -> InAppBrowserStore {
        cachedMatchFirefoxUA = matchFirefoxUA
        cachedProtectedHosts = protectedHosts

        if item.isDefaultHome {
            if let existingActive = activeTabRecord {
                activeTabID = existingActive.id
                let st = storeForTab(existingActive.id)
                activeStoreRef = st
                return st
            }
            let createdID = createNewTab(url: Self.defaultHomeURL, title: "DuckDuckGo", activate: true)
            let st = storeForTab(createdID)
            activeStoreRef = st
            return st
        }

        let targetKey = Self.normalizedURLKey(item.url)
        if let match = tabs.first(where: { tab in
            guard let tabURL = URL(string: tab.url) else { return false }
            return Self.normalizedURLKey(tabURL) == targetKey
        }) {
            if activeTabID != match.id {
                snapshotAndPauseActiveIfNeeded(switchingTo: match.id)
                activeTabID = match.id
                schedulePersist()
            }
            let st = storeForTab(match.id)
            activeStoreRef = st
            return st
        }

        let createdID = createNewTab(url: item.url, title: item.initialTitle, activate: true)
        let st = storeForTab(createdID)
        activeStoreRef = st
        return st
    }

    func activeStore(matchFirefoxUA: Bool, protectedHosts: [String]) -> InAppBrowserStore {
        cachedMatchFirefoxUA = matchFirefoxUA
        cachedProtectedHosts = protectedHosts
        if let record = activeTabRecord {
            if activeTabID != record.id {
                activeTabID = record.id
            }
            let st = storeForTab(record.id)
            if activeStoreRef !== st {
                activeStoreRef = st
            }
            return st
        }
        let createdID = createNewTab(url: Self.defaultHomeURL, title: "DuckDuckGo", activate: true)
        let st = storeForTab(createdID)
        activeStoreRef = st
        return st
    }

    @discardableResult
    func createNewTab(
        url: URL = InAppBrowserSessionManager.defaultHomeURL,
        title: String = "",
        activate: Bool = true
    ) -> UUID {
        let safeURL = Self.isAllowedWebURL(url) ? url : Self.defaultHomeURL
        let cleanTitle = Self.cleanTitle(title)
        if tabs.count >= maxTabs {
            if let victimIdx = tabs.firstIndex(where: { $0.id != activeTabID }) {
                let victimID = tabs[victimIdx].id
                removeLiveStore(for: victimID)
                tabs.remove(at: victimIdx)
            } else if !tabs.isEmpty {
                let victimID = tabs[0].id
                removeLiveStore(for: victimID)
                tabs.remove(at: 0)
            }
        }
        let record = InAppBrowserTabRecord(
            url: safeURL.absoluteString,
            title: cleanTitle,
            isDesktopMode: UIDevice.current.userInterfaceIdiom == .pad,
            updatedAt: Date()
        )
        if activate {
            snapshotAndPauseActiveIfNeeded(switchingTo: record.id)
        }
        tabs.append(record)
        if activate || activeTabID == nil {
            activeTabID = record.id
            activeStoreRef = storeForTab(record.id)
        }
        recordHistory(url: safeURL, title: cleanTitle)
        persistNow()
        return record.id
    }

    func selectTab(_ id: UUID) {
        guard tabs.contains(where: { $0.id == id }) else { return }
        if activeTabID != id {
            snapshotAndPauseActiveIfNeeded(switchingTo: id)
            activeTabID = id
            activeStoreRef = storeForTab(id)
            schedulePersist()
        } else if activeStoreRef == nil {
            activeStoreRef = storeForTab(id)
        }
    }

    func closeTab(_ id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let wasActive = (activeTabID == id)
        removeLiveStore(for: id)
        tabs.remove(at: idx)

        if tabs.isEmpty {
            _ = createNewTab(url: Self.defaultHomeURL, title: "DuckDuckGo", activate: true)
            return
        }

        if wasActive {
            let nextIdx = min(idx, tabs.count - 1)
            let nextID = tabs[nextIdx].id
            activeTabID = nextID
            activeStoreRef = storeForTab(nextID)
        }
        persistNow()
    }

    func closeAllTabs() {
        for (_, store) in liveStores {
            store.prepareForDismiss()
        }
        liveStores.removeAll()
        liveOrder.removeAll()
        tabs.removeAll()
        activeTabID = nil
        _ = createNewTab(url: Self.defaultHomeURL, title: "DuckDuckGo", activate: true)
    }

    func openHistoryURLInActiveTab(_ urlString: String, title: String) {
        guard let url = URL(string: urlString), Self.isAllowedWebURL(url) else { return }
        let store = activeStore(matchFirefoxUA: cachedMatchFirefoxUA, protectedHosts: cachedProtectedHosts)
        let cleanTitle = Self.cleanTitle(title)
        if let aid = activeTabID, let idx = tabs.firstIndex(where: { $0.id == aid }) {
            let urlChanged = tabs[idx].url != url.absoluteString
            tabs[idx].url = url.absoluteString
            if !cleanTitle.isEmpty {
                tabs[idx].title = cleanTitle
            } else if urlChanged {
                tabs[idx].title = ""
            }
            tabs[idx].updatedAt = Date()
            tabs[idx].interactionStateBase64 = nil
        }
        store.load(urlString: url.absoluteString)
        recordHistory(url: url, title: cleanTitle)
    }

    func openHistoryURLInNewTab(_ urlString: String, title: String) {
        guard let url = URL(string: urlString), Self.isAllowedWebURL(url) else { return }
        _ = createNewTab(url: url, title: title, activate: true)
    }

    func recordHistory(url: URL, title: String) {
        guard Self.isAllowedWebURL(url) else { return }
        let urlStr = url.absoluteString
        let cleanTitle = Self.cleanTitle(title)
        if let idx = history.firstIndex(where: { $0.url == urlStr }) {
            let existing = history.remove(at: idx)
            let mergedTitle = cleanTitle.isEmpty ? existing.title : cleanTitle
            history.insert(
                InAppBrowserHistoryEntry(id: existing.id, url: urlStr, title: mergedTitle, visitedAt: Date()),
                at: 0
            )
        } else {
            history.insert(
                InAppBrowserHistoryEntry(url: urlStr, title: cleanTitle, visitedAt: Date()),
                at: 0
            )
        }
        if history.count > maxHistory {
            history.removeSubrange(maxHistory..<history.count)
        }
        schedulePersist()
    }

    func updateHistoryTitleIfPresent(url: URL, title: String) {
        let cleanTitle = Self.cleanTitle(title)
        guard !cleanTitle.isEmpty else { return }
        let urlStr = url.absoluteString
        if let idx = history.firstIndex(where: { $0.url == urlStr }), history[idx].title != cleanTitle {
            history[idx].title = cleanTitle
            schedulePersist()
        }
    }

    func deleteHistoryEntry(id: UUID) {
        history.removeAll { $0.id == id }
        persistNow()
    }

    func clearHistory() {
        history.removeAll()
        persistNow()
    }

    func saveAndPauseOnDismiss() {
        snapshotAllLiveTabs(pauseMedia: true)
        persistNow()
    }

    func storeForTab(_ id: UUID) -> InAppBrowserStore {
        if let existing = liveStores[id] {
            touchLiveOrder(id)
            return existing
        }
        guard let record = tabs.first(where: { $0.id == id }) else {
            let fallbackID = createNewTab(url: Self.defaultHomeURL, title: "DuckDuckGo", activate: true)
            return storeForTab(fallbackID)
        }
        let targetURL = URL(string: record.url).flatMap { Self.isAllowedWebURL($0) ? $0 : nil } ?? Self.defaultHomeURL
        let stateData = record.interactionStateBase64.flatMap { Data(base64Encoded: $0) }
        let store = InAppBrowserStore(
            initialURL: targetURL,
            initialTitle: record.title,
            matchFirefoxUA: cachedMatchFirefoxUA,
            protectedHosts: cachedProtectedHosts,
            initialDesktopMode: record.isDesktopMode,
            initialInteractionState: stateData
        )
        store.onNavigationChanged = { [weak self] url, title, isDesktop, interactionData, isNewURL in
            DispatchQueue.main.async {
                self?.handleTabStateChanged(
                    tabID: id,
                    url: url,
                    title: title,
                    isDesktopMode: isDesktop,
                    interactionData: interactionData,
                    recordVisit: isNewURL
                )
            }
        }
        liveStores[id] = store
        touchLiveOrder(id)
        evictExcessLiveStoresIfNeeded()
        return store
    }

    private func handleTabStateChanged(
        tabID: UUID,
        url: URL,
        title: String,
        isDesktopMode: Bool,
        interactionData: Data?,
        recordVisit: Bool
    ) {
        guard Self.isAllowedWebURL(url) else { return }
        let cleanTitle = Self.cleanTitle(title)
        if let idx = tabs.firstIndex(where: { $0.id == tabID }) {
            let urlChanged = tabs[idx].url != url.absoluteString
            tabs[idx].url = url.absoluteString
            if !cleanTitle.isEmpty {
                tabs[idx].title = cleanTitle
            } else if urlChanged {
                tabs[idx].title = ""
            }
            tabs[idx].isDesktopMode = isDesktopMode
            tabs[idx].updatedAt = Date()
            if let data = interactionData, !data.isEmpty {
                if data.count <= maxInteractionStateBytes {
                    tabs[idx].interactionStateBase64 = data.base64EncodedString()
                } else {
                    // Never keep a stale interactionState from an earlier URL when current state exceeds cap.
                    tabs[idx].interactionStateBase64 = nil
                }
            } else if urlChanged {
                tabs[idx].interactionStateBase64 = nil
            }
        }
        if recordVisit {
            recordHistory(url: url, title: cleanTitle)
        } else {
            updateHistoryTitleIfPresent(url: url, title: cleanTitle)
            schedulePersist()
        }
    }

    private func snapshotAndPauseActiveIfNeeded(switchingTo nextID: UUID) {
        guard let curID = activeTabID, curID != nextID, let curStore = liveStores[curID] else { return }
        applySnapshot(from: curStore, tabID: curID)
        curStore.pauseMediaAndStopMonitoring()
    }

    private func snapshotAllLiveTabs(pauseMedia: Bool) {
        for (id, store) in liveStores {
            applySnapshot(from: store, tabID: id)
            if pauseMedia {
                store.pauseMediaAndStopMonitoring()
            }
        }
    }

    private func applySnapshot(from store: InAppBrowserStore, tabID: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let snap = store.snapshotState()
        let urlChanged = Self.isAllowedWebURL(snap.url) && tabs[idx].url != snap.url.absoluteString
        if Self.isAllowedWebURL(snap.url) {
            tabs[idx].url = snap.url.absoluteString
        }
        let cleanTitle = Self.cleanTitle(snap.title)
        if !cleanTitle.isEmpty {
            tabs[idx].title = cleanTitle
        } else if urlChanged {
            tabs[idx].title = ""
        }
        tabs[idx].isDesktopMode = snap.isDesktopMode
        tabs[idx].updatedAt = Date()
        if let data = snap.interactionState, !data.isEmpty {
            if data.count <= maxInteractionStateBytes {
                tabs[idx].interactionStateBase64 = data.base64EncodedString()
            } else {
                tabs[idx].interactionStateBase64 = nil
            }
        } else if urlChanged {
            tabs[idx].interactionStateBase64 = nil
        }
    }

    private func touchLiveOrder(_ id: UUID) {
        liveOrder.removeAll { $0 == id }
        liveOrder.append(id)
    }

    private func removeLiveStore(for id: UUID) {
        if let store = liveStores.removeValue(forKey: id) {
            store.prepareForDismiss()
        }
        liveOrder.removeAll { $0 == id }
    }

    private func evictExcessLiveStoresIfNeeded() {
        while liveOrder.count > maxLiveStores {
            guard let victimID = liveOrder.first(where: { $0 != activeTabID }) else { break }
            if let victimStore = liveStores[victimID] {
                applySnapshot(from: victimStore, tabID: victimID)
            }
            removeLiveStore(for: victimID)
        }
    }

    private static func cleanTitle(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if singleLine.count > 200 {
            return String(singleLine.prefix(200))
        }
        return singleLine
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: stateURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(InAppBrowserPersistedState.self, from: data) else { return }
        let validTabs = decoded.tabs.filter { rec in
            guard let u = URL(string: rec.url) else { return false }
            return Self.isAllowedWebURL(u)
        }
        self.tabs = Array(validTabs.prefix(maxTabs))
        if let aid = decoded.activeTabID, self.tabs.contains(where: { $0.id == aid }) {
            self.activeTabID = aid
        } else {
            self.activeTabID = self.tabs.first?.id
        }
        let validHistory = decoded.history.filter { entry in
            guard let u = URL(string: entry.url) else { return false }
            return Self.isAllowedWebURL(u)
        }
        self.history = Array(validHistory.sorted { $0.visitedAt > $1.visitedAt }.prefix(maxHistory))
    }

    private func schedulePersist() {
        persistWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.persistNow()
        }
        persistWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func persistNow() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        let payload = InAppBrowserPersistedState(
            tabs: tabs,
            activeTabID: activeTabID,
            history: history
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(payload) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }
}

struct InAppBrowserTabsSheet: View {
    @ObservedObject var session: InAppBrowserSessionManager
    @Environment(\.dismiss) private var dismiss
    @State private var confirmCloseAll = false

    private let accentPink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)
    private static let relFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    var body: some View {
        NavigationStack {
            List {
                ForEach(session.tabs) { tab in
                    let isActive = tab.id == session.activeTabID
                    HStack(spacing: 12) {
                        Button {
                            session.selectTab(tab.id)
                            dismiss()
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(isActive ? accentPink : Color.white.opacity(0.22))
                                    .frame(width: 8, height: 8)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(tab.title.isEmpty ? InAppBrowserSessionManager.displayHost(for: tab.url) : tab.title)
                                        .font(.system(size: 14, weight: isActive ? .semibold : .medium))
                                        .foregroundColor(.white)
                                        .lineLimit(1)
                                    Text("\(InAppBrowserSessionManager.displayHost(for: tab.url)) · \(Self.relFormatter.localizedString(for: tab.updatedAt, relativeTo: Date()))")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            session.closeTab(tab.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close tab")
                    }
                    .listRowBackground(isActive ? accentPink.opacity(0.14) : Color.white.opacity(0.05))
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 18.0 / 255.0))
            .navigationTitle("Tabs (\(session.tabs.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if session.tabs.count > 1 {
                        Button("Close All", role: .destructive) {
                            confirmCloseAll = true
                        }
                        .foregroundColor(.red)
                    }
                }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button {
                        _ = session.createNewTab(title: "DuckDuckGo", activate: true)
                        dismiss()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .accessibilityLabel("New DuckDuckGo Tab")

                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                "Close all \(session.tabs.count) open tabs?",
                isPresented: $confirmCloseAll,
                titleVisibility: .visible
            ) {
                Button("Close All Tabs", role: .destructive) {
                    session.closeAllTabs()
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .preferredColorScheme(.dark)
    }
}

struct InAppBrowserHistorySheet: View {
    @ObservedObject var session: InAppBrowserSessionManager
    let onSelectURL: (String, String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchQuery = ""
    @State private var confirmClear = false

    private let accentPink = Color(red: 1.0, green: 88.0 / 255.0, blue: 120.0 / 255.0)
    private static let relFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private var filteredEntries: [InAppBrowserHistoryEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return session.history }
        return session.history.filter {
            $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.secondary)
                    TextField("Search history", text: $searchQuery)
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 14))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.white.opacity(0.09))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if filteredEntries.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Image(systemName: "clock")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary)
                        Text(searchQuery.isEmpty ? "No History Yet" : "No Matching History")
                            .font(.headline)
                            .foregroundColor(.white)
                        Text(searchQuery.isEmpty ? "Pages you visit in the DuckDuckGo browser are saved here automatically." : "Try another search term.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                        Spacer()
                    }
                } else {
                    List {
                        ForEach(filteredEntries) { entry in
                            HStack(spacing: 10) {
                                Button {
                                    onSelectURL(entry.url, entry.title, false)
                                    dismiss()
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(entry.title.isEmpty ? InAppBrowserSessionManager.displayHost(for: entry.url) : entry.title)
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundColor(.white)
                                            .lineLimit(1)
                                        Text("\(InAppBrowserSessionManager.displayHost(for: entry.url)) · \(Self.relFormatter.localizedString(for: entry.visitedAt, relativeTo: Date()))")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    onSelectURL(entry.url, entry.title, true)
                                    dismiss()
                                } label: {
                                    Image(systemName: "plus.square.on.square")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(accentPink)
                                        .frame(width: 32, height: 32)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Open in new tab")
                            }
                            .listRowBackground(Color.white.opacity(0.05))
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    session.deleteHistoryEntry(id: entry.id)
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 18.0 / 255.0))
            .navigationTitle("History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !session.history.isEmpty {
                        Button("Clear", role: .destructive) {
                            confirmClear = true
                        }
                        .foregroundColor(.red)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .confirmationDialog(
                "Clear all saved browsing history?",
                isPresented: $confirmClear,
                titleVisibility: .visible
            ) {
                Button("Clear History", role: .destructive) {
                    session.clearHistory()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .preferredColorScheme(.dark)
    }
}
