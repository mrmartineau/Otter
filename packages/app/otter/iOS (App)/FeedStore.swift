//
//  FeedStore.swift
//  iOS (App)
//
//  Feed items, read and starred state, and subscriptions. All on this device.
//
//  ponytail: state lives in UserDefaults, not CloudKit. Add CloudKit when a
//  second device matters; the shape (sets of item IDs) maps straight onto it.
//

import Combine
import Foundation

@MainActor
final class FeedStore: ObservableObject {
    static let shared = FeedStore()

    static let builtIn: [any FeedSource] = [HackerNewsSource(), LobstersSource(), RSSSource.techmeme, RSSSource.pinboard]

    @Published private(set) var itemsBySource: [String: [FeedItem]] = [:]
    @Published private(set) var errorsBySource: [String: String] = [:]
    @Published private(set) var refreshing: Set<String> = []
    @Published private(set) var subscriptions: [FeedSubscription] = [] {
        didSet { rebuildMenu() }
    }
    /// Built-in sources switched off in Settings.
    @Published private(set) var disabledBuiltIn: Set<String> = [] {
        didSet { rebuildMenu() }
    }
    /// The feed picker, built once per change to the feed list, not on every
    /// render. Refreshes publish many times a second; rebuilding the menu on
    /// each of those left it stuck half open.
    @Published private(set) var menu = FeedMenu()
    @Published private(set) var readIDs: Set<String> = []
    @Published private(set) var starredIDs: Set<String> = []
    /// Starred items outlive their feed, so they are kept whole.
    @Published private(set) var starred: [FeedItem] = []
    /// When each source last came back with items — staleness and the
    /// "Updated …" line both read this, so a failed fetch counts as neither.
    @Published private(set) var lastRefreshBySource: [String: Date] = [:]

    private let cache = DiskCache(fileName: "feeds.json")
    private let defaults = UserDefaults.standard
    /// The last snapshot write, so the next one waits for it.
    private var persisting: Task<Void, Never>?

    nonisolated private struct Snapshot: Codable {
        var items: [String: [FeedItem]]
        var starred: [FeedItem]
        /// Optional so snapshots written before this existed still decode.
        var lastRefreshBySource: [String: Date]?
    }

    private init() {
        subscriptions = defaults.data(forKey: "feeds.subscriptions")
            .flatMap { try? JSONDecoder().decode([FeedSubscription].self, from: $0) } ?? []
        disabledBuiltIn = Set(defaults.stringArray(forKey: "feeds.disabled") ?? [])
        readIDs = Set(defaults.stringArray(forKey: "feeds.read") ?? [])
        starredIDs = Set(defaults.stringArray(forKey: "feeds.starred") ?? [])
        if let snapshot = cache.load(Snapshot.self) {
            itemsBySource = snapshot.items
            starred = snapshot.starred
            lastRefreshBySource = snapshot.lastRefreshBySource ?? [:]
        }
        rebuildMenu()
        Task.detached(priority: .background) { await FeedCache.shared.sweep() }
    }

    private func rebuildMenu() {
        let entry = { (s: FeedSubscription) in FeedMenu.Entry(id: s.id, title: s.title) }
        let next = FeedMenu(
            builtIn: Self.builtIn.filter(isEnabled).map { FeedMenu.Entry(id: $0.id, title: $0.title) },
            folders: folders.map { FeedMenu.Folder(name: $0, feeds: subscriptions(in: $0).map(entry)) },
            loose: subscriptions(in: nil).map(entry),
            hasSubscriptions: !subscriptions.isEmpty
        )
        if next != menu { menu = next }
    }

    var sources: [any FeedSource] {
        Self.builtIn.filter { !disabledBuiltIn.contains($0.id) } + subscriptions.map { RSSSource(id: $0.id, title: $0.title, url: URL(string: $0.url) ?? URL(string: "https://invalid")!) }
    }

    func items(for sourceID: String) -> [FeedItem] {
        itemsBySource[sourceID] ?? []
    }

    /// Folder names from the OPML import, sorted. Feeds without one are loose.
    var folders: [String] {
        Array(Set(subscriptions.flatMap(\.folders))).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// A feed in several folders shows up in each. `nil` is the loose feeds.
    func subscriptions(in folder: String?) -> [FeedSubscription] {
        subscriptions
            .filter { folder.map($0.folders.contains) ?? $0.folders.isEmpty }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    /// Every subscribed feed, or one folder's, merged newest first.
    func mergedItems(folder: String? = nil, all: Bool = false) -> [FeedItem] {
        let ids = (all ? subscriptions : subscriptions(in: folder)).map(\.id)
        return ids.flatMap { items(for: $0) }
            .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
    }

    /// Replaces the folders a feed is in. Empty makes it loose.
    func setFolders(_ folders: [String], for subscription: FeedSubscription) {
        guard let index = subscriptions.firstIndex(where: { $0.id == subscription.id }) else { return }
        subscriptions[index].folders = folders
        saveSubscriptions()
    }

    func title(forSource id: String) -> String? {
        menu.titles[id]
    }

    func isRead(_ item: FeedItem) -> Bool { readIDs.contains(item.id) }
    func isStarred(_ item: FeedItem) -> Bool { starredIDs.contains(item.id) }

    /// The oldest successful sync across these sources — the honest answer for
    /// a merged view. Sources that have never synced are skipped.
    func lastRefresh(forSources ids: [String]) -> Date? {
        ids.compactMap { lastRefreshBySource[$0] }.min()
    }

    /// A source nobody has heard from in ten minutes, or ever.
    func isStale(_ source: any FeedSource) -> Bool {
        guard let last = lastRefreshBySource[source.id] else { return true }
        return Date().timeIntervalSince(last) > 10 * 60
    }

    // MARK: - Refresh

    /// Fetches only the sources that are actually stale, so one broken feed
    /// retrying does not drag every healthy one along with it.
    func refreshIfStale() async {
        await refresh(sources.filter(isStale))
    }

    func refreshAll() async {
        await refresh(sources)
    }

    private func refresh(_ sources: [any FeedSource]) async {
        guard !sources.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask { await self.refresh(source, persisting: false) }
            }
        }
        // Once for the batch, and awaited: background refresh marks its task
        // done when this returns, and iOS may suspend before a pending write.
        persist()
        await persisting?.value
    }

    func refresh(_ source: any FeedSource, persisting: Bool = true) async {
        refreshing.insert(source.id)
        defer { refreshing.remove(source.id) }

        do {
            // Detached so decoding and parsing run off the main actor. On it,
            // every feed parsed in turn, and the UI and Hacker News waited
            // behind them.
            // A detached task does not inherit cancellation, so cancel it by
            // hand when this task is cancelled.
            let fetch = Task.detached(priority: .userInitiated) {
                try await source.fetch()
            }
            let items = try await withTaskCancellationHandler {
                try await fetch.value
            } onCancel: {
                fetch.cancel()
            }
            // A late result must not overwrite a newer refresh.
            try Task.checkCancellation()
            itemsBySource[source.id] = items
            errorsBySource[source.id] = nil
            lastRefreshBySource[source.id] = Date()
            if persisting { persist() }
        } catch {
            // Leaving the tab cancels the fetch. That is not a failure, and
            // reporting it would paper over the last real error.
            guard !Task.isCancelled else { return }
            errorsBySource[source.id] = error.localizedDescription
        }
    }

    // MARK: - State

    func markRead(_ item: FeedItem, read: Bool = true) {
        if read { readIDs.insert(item.id) } else { readIDs.remove(item.id) }
        // Keep the set bounded; anything older than the newest 3000 is long gone from every feed.
        if readIDs.count > 3000 { readIDs = Set(readIDs.suffix(2000)) }
        defaults.set(Array(readIDs), forKey: "feeds.read")
    }

    func markAllRead(sourceID: String) {
        for item in items(for: sourceID) { readIDs.insert(item.id) }
        defaults.set(Array(readIDs), forKey: "feeds.read")
    }

    func toggleStar(_ item: FeedItem) {
        if starredIDs.contains(item.id) {
            starredIDs.remove(item.id)
            starred.removeAll { $0.id == item.id }
        } else {
            starredIDs.insert(item.id)
            starred.insert(item, at: 0)
        }
        defaults.set(Array(starredIDs), forKey: "feeds.starred")
        persist()
    }

    func isEnabled(_ source: any FeedSource) -> Bool {
        !disabledBuiltIn.contains(source.id)
    }

    func setEnabled(_ enabled: Bool, source: any FeedSource) {
        if enabled { disabledBuiltIn.remove(source.id) } else { disabledBuiltIn.insert(source.id) }
        defaults.set(Array(disabledBuiltIn), forKey: "feeds.disabled")
        if enabled, items(for: source.id).isEmpty {
            Task { await refresh(source) }
        }
    }

    // MARK: - Subscriptions

    /// Fetches the feed once to prove it parses and to pick up its title.
    @discardableResult
    func subscribe(url rawURL: String, title: String? = nil, folder: String? = nil) async throws -> FeedSubscription {
        var text = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text), url.host != nil else { throw FeedError.unreadable("That isn't a URL.") }

        if let existing = subscriptions.first(where: { $0.url == url.absoluteString }) { return existing }

        let id = "rss:" + UUID().uuidString
        let parsed = try await RSSSource.load(url, sourceID: id)
        let subscription = FeedSubscription(id: id, url: url.absoluteString, title: title ?? parsed.title ?? url.host ?? text, folders: folder.map { [$0] } ?? [])
        subscriptions.append(subscription)
        itemsBySource[id] = parsed.items
        lastRefreshBySource[id] = Date()
        saveSubscriptions()
        persist()
        return subscription
    }

    func unsubscribe(_ subscription: FeedSubscription) {
        subscriptions.removeAll { $0.id == subscription.id }
        itemsBySource[subscription.id] = nil
        saveSubscriptions()
        persist()
    }

    /// Drops every subscribed feed. Built-in sources and starred items stay.
    func unsubscribeAll() {
        for subscription in subscriptions { itemsBySource[subscription.id] = nil }
        subscriptions = []
        saveSubscriptions()
        persist()
    }

    /// Imports every `<outline xmlUrl=…>`, then fetches them all at once.
    /// Feeds that fail still stay subscribed — a site that is down today may
    /// be back tomorrow — and are listed with the reason so the caller can say so.
    func importOPML(_ data: Data) async -> (added: Int, failed: [String]) {
        // The same feed under two folders is one subscription in both. A feed
        // already subscribed picks up the folders it was missing.
        var byURL = Dictionary(subscriptions.enumerated().map { ($1.url, $0) }, uniquingKeysWith: { a, _ in a })
        var new: [FeedSubscription] = []
        for outline in OPML.feeds(in: data) {
            let text = outline.url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: text), let host = url.host else { continue }
            let key = url.absoluteString
            if let index = byURL[key] {
                guard let folder = outline.folder else { continue }
                if index < subscriptions.count {
                    if !subscriptions[index].folders.contains(folder) { subscriptions[index].folders.append(folder) }
                } else {
                    let i = index - subscriptions.count
                    if !new[i].folders.contains(folder) { new[i].folders.append(folder) }
                }
            } else {
                byURL[key] = subscriptions.count + new.count
                new.append(FeedSubscription(id: "rss:" + UUID().uuidString, url: key, title: outline.title ?? host, folders: outline.folder.map { [$0] } ?? []))
            }
        }
        subscriptions += new
        saveSubscriptions()

        let ids = Set(new.map(\.id))
        await refresh(sources.filter { ids.contains($0.id) })
        let failed = new.compactMap { s in errorsBySource[s.id].map { "\(s.title): \($0)" } }
        return (new.count, failed)
    }

    func exportOPML() -> String {
        OPML.document(subscriptions)
    }

    private func saveSubscriptions() {
        defaults.set(try? JSONEncoder().encode(subscriptions), forKey: "feeds.subscriptions")
    }

    /// Encodes and writes off the main actor, one write after another so an
    /// older snapshot never lands on top of a newer one.
    private func persist() {
        let snapshot = Snapshot(
            items: itemsBySource,
            starred: starred,
            lastRefreshBySource: lastRefreshBySource
        )
        let cache = cache
        let previous = persisting
        persisting = Task.detached(priority: .utility) {
            await previous?.value
            cache.store((try? JSONEncoder().encode(snapshot)) ?? Data())
        }
    }
}

nonisolated enum OPML {
    struct Outline {
        let url: String
        let title: String?
        let folder: String?
    }

    static func feeds(in data: Data) -> [Outline] {
        let collector = Collector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.parse()
        return collector.outlines
    }

    static func document(_ subscriptions: [FeedSubscription]) -> String {
        let escape = { (s: String) in
            s.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        let feed = { (s: FeedSubscription, indent: String) in
            "\(indent)<outline type=\"rss\" text=\"\(escape(s.title))\" title=\"\(escape(s.title))\" xmlUrl=\"\(escape(s.url))\"/>"
        }
        var lines = subscriptions.filter { $0.folders.isEmpty }.map { feed($0, "    ") }
        let folders = Array(Set(subscriptions.flatMap(\.folders))).sorted()
        for folder in folders {
            lines.append("    <outline text=\"\(escape(folder))\" title=\"\(escape(folder))\">")
            lines += subscriptions.filter { $0.folders.contains(folder) }.map { feed($0, "      ") }
            lines.append("    </outline>")
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Otter Reader subscriptions</title></head>
          <body>
        \(lines.joined(separator: "\n"))
          </body>
        </opml>
        """
    }

    /// An `<outline>` without `xmlUrl` is a folder; the ones inside it carry
    /// its name. Feedly exports one level, but deeper nesting joins with " / ".
    nonisolated private final class Collector: NSObject, XMLParserDelegate {
        var outlines: [Outline] = []
        private var folders: [String] = []
        private var isFolder: [Bool] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            guard name == "outline" else { return }
            let title = attributes["title"] ?? attributes["text"]

            if let url = attributes["xmlUrl"], !url.isEmpty {
                isFolder.append(false)
                outlines.append(Outline(url: url, title: title, folder: folders.isEmpty ? nil : folders.joined(separator: " / ")))
            } else {
                isFolder.append(true)
                folders.append(title ?? "Folder")
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard name == "outline", let folder = isFolder.popLast() else { return }
            if folder { folders.removeLast() }
        }
    }
}

/// What the feed picker shows. Plain values, so SwiftUI can tell when it has
/// not changed and skip redrawing the menu.
struct FeedMenu: Equatable {
    struct Entry: Equatable, Identifiable {
        let id: String
        let title: String
    }

    struct Folder: Equatable, Identifiable {
        let name: String
        let feeds: [Entry]
        var id: String { name }
    }

    var builtIn: [Entry] = []
    var folders: [Folder] = []
    var loose: [Entry] = []
    var hasSubscriptions = false

    /// Source titles by id, for the "which feed" line in merged views.
    private(set) var titles: [String: String] = [:]

    init(builtIn: [Entry] = [], folders: [Folder] = [], loose: [Entry] = [], hasSubscriptions: Bool = false) {
        self.builtIn = builtIn
        self.folders = folders
        self.loose = loose
        self.hasSubscriptions = hasSubscriptions
        titles = Dictionary((builtIn + loose + folders.flatMap(\.feeds)).map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })
    }
}
