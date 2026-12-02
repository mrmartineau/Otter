//
//  FeedsView.swift
//  iOS (App)
//
//  The Feeds tab: one list, a strip of sources above it. Saving a story to
//  Read later is the moment the app asks for an account.
//

import SwiftUI

/// The screens a story opens. They live in the Feeds stack so they can be saved.
nonisolated enum FeedDestination: Hashable, Codable {
    case comments(FeedItem)
    case reader(FeedItem)
}

struct FeedsView: View {
    @ObservedObject var model: OtterAppModel
    @ObservedObject private var store = FeedStore.shared
    @ObservedObject private var reading = ReadingStore.shared

    /// "starred" is a virtual source: everything starred across feeds.
    @AppStorage("feeds.selected") private var selected = "hn"
    @Restored("path.feeds") private var path: [FeedDestination] = []
    /// Feed stories are usually articles; the reader shows "Open in browser"
    /// when a page turns out not to be one.
    @AppStorage("feeds.openInReader") private var openInReader = true
    @State private var isAddingFeed = false
    @State private var newFeedURL = ""
    @State private var message: String?
    @State private var query = ""
    @State private var isEditingFolders = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    /// What the list shows. Sources by id, plus virtual views: "starred",
    /// "all" (every subscription merged) and "folder:<name>".
    private var current: String {
        if selected == "starred" || selected == "all" { return selected }
        let menu = store.menu
        if selected.hasPrefix("folder:"), menu.folders.contains(where: { $0.name == selected.dropFirst(7) }) { return selected }
        if menu.titles[selected] != nil { return selected }
        return menu.builtIn.first?.id ?? store.subscriptions.first?.id ?? "starred"
    }

    private var currentFolder: String? {
        current.hasPrefix("folder:") ? String(current.dropFirst(7)) : nil
    }

    /// Merged views mix feeds, so rows say which feed a story came from.
    private var isMerged: Bool {
        current == "all" || current == "starred" || currentFolder != nil
    }

    private var items: [FeedItem] {
        switch current {
        case "starred": return store.starred
        case "all": return store.mergedItems(all: true)
        default:
            if let currentFolder { return store.mergedItems(folder: currentFolder) }
            return store.items(for: current)
        }
    }

    /// `items` narrowed by the search box: title, summary, author, site, feed name.
    private var shownItems: [FeedItem] {
        let words = query.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return items }
        return items.filter { item in
            let text = [item.title, item.summary, item.author, item.host, store.title(forSource: item.sourceID)]
                .compactMap { $0 }.joined(separator: " ")
            return words.allSatisfy { text.localizedCaseInsensitiveContains($0) }
        }
    }

    /// The feed on screen, when it is a subscription (not built in, not a merged view).
    private var selectedSubscription: FeedSubscription? {
        store.subscriptions.first { $0.id == current }
    }

    /// The sources the current view draws from — what "syncing" refers to.
    private var currentSourceIDs: [String] {
        switch current {
        case "starred": return []
        case "all": return store.subscriptions.map(\.id)
        default:
            if let currentFolder { return store.subscriptions(in: currentFolder).map(\.id) }
            return [current]
        }
    }

    /// The line under the feed name: a fetch in flight, else when one last landed.
    /// `Text(_:format: .relative)` keeps itself up to date, so no timer is needed.
    @ViewBuilder
    private var syncStatus: some View {
        if currentSourceIDs.contains(where: store.refreshing.contains) {
            Text("Syncing\u{2026}")
        } else if currentSourceIDs.contains(where: { store.errorsBySource[$0] != nil }) {
            // Old stories are still on screen, so say why they are old.
            Text("Couldn't refresh")
                .foregroundStyle(.orange)
        } else if let date = store.lastRefresh(forSources: currentSourceIDs) {
            Text("Updated ") + Text(date, format: .relative(presentation: .named, unitsStyle: .abbreviated))
        }
    }

    private var selectedSource: (any FeedSource)? {
        store.sources.first { $0.id == current }
    }

    private var currentTitle: String {
        switch current {
        case "starred": return "Starred"
        case "all": return "All feeds"
        default: return currentFolder ?? selectedSource?.title ?? "Feeds"
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            list
            .navigationTitle(currentTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    FeedSourceMenu(menu: store.menu, current: current, title: currentTitle) { selected = $0 }
                        .equatable()
                }

                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(currentTitle)
                            .font(.headline)
                            .lineLimit(1)

                        syncStatus
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            isAddingFeed = true
                        } label: {
                            Label("Add feed…", systemImage: "plus")
                        }
                        if selectedSubscription != nil {
                            Button {
                                isEditingFolders = true
                            } label: {
                                Label(
                                    folderSummary,
                                    systemImage: "folder"
                                )
                            }
                        }
                        if selectedSource != nil {
                            Button {
                                store.markAllRead(sourceID: current)
                            } label: {
                                Label("Mark all as read", systemImage: "checkmark.circle")
                            }
                        }
                        Button {
                            Task { await store.refreshAll() }
                        } label: {
                            Label("Refresh all", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
            .navigationDestination(for: FeedDestination.self) { destination in
                switch destination {
                case let .comments(item):
                    CommentsView(item: item)
                case let .reader(item):
                    if let url = item.linkURL {
                        ArticleReaderView(url: url, title: item.title)
                    }
                }
            }
            .task { await store.refreshIfStale() }
            .onChange(of: current) { query = "" }
            .sheet(isPresented: $isEditingFolders) {
                if let selectedSubscription { FeedFoldersSheet(subscriptionID: selectedSubscription.id) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await store.refreshIfStale() } }
            }
            .alert("Add feed", isPresented: $isAddingFeed) {
                TextField("https://example.com/feed.xml", text: $newFeedURL)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                Button("Add") {
                    let url = newFeedURL
                    newFeedURL = ""
                    Task {
                        do {
                            let subscription = try await store.subscribe(url: url)
                            selected = subscription.id
                        } catch {
                            message = error.localizedDescription
                        }
                    }
                }
                Button("Cancel", role: .cancel) { newFeedURL = "" }
            }
            .alert("Feeds", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK") {}
            } message: {
                Text(message ?? "")
            }
        }
    }

    /// "Folders" and where the feed is now, so the menu answers the question.
    private var folderSummary: String {
        guard let folders = selectedSubscription?.folders, !folders.isEmpty else { return "Folders: none" }
        return "Folders: " + folders.joined(separator: ", ")
    }

    private var list: some View {
        List {
            ForEach(shownItems) { item in
                FeedRow(
                    item: item,
                    isRead: store.isRead(item),
                    isStarred: store.isStarred(item),
                    sourceTitle: isMerged ? store.title(forSource: item.sourceID) : nil,
                    onComments: { push(.comments(item)) }
                )
                    .listRowBackground(Color.clear)
                    .contentShape(Rectangle())
                    .onTapGesture { open(item) }
                    .swipeActions(edge: .trailing) {
                        Button {
                            readLater(item)
                        } label: {
                            Label("Read later", systemImage: "book")
                        }
                        .tint(.accentColor)

                        Button {
                            store.toggleStar(item)
                        } label: {
                            Label(store.isStarred(item) ? "Unstar" : "Star", systemImage: store.isStarred(item) ? "star.slash" : "star")
                        }
                        .tint(.yellow)
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            store.markRead(item, read: !store.isRead(item))
                        } label: {
                            Label(
                                store.isRead(item) ? "Unread" : "Read",
                                systemImage: store.isRead(item) ? "circle" : "checkmark.circle"
                            )
                        }
                        .tint(.gray)
                    }
                    .contextMenu {
                        if let url = item.linkURL {
                            Button {
                                store.markRead(item)
                                openURL(url)
                            } label: {
                                Label("Open in browser", systemImage: "safari")
                            }
                            Button {
                                UIPasteboard.general.string = url.absoluteString
                            } label: {
                                Label("Copy link", systemImage: "doc.on.doc")
                            }
                            ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                        }
                        if item.commentsRef != nil {
                            Button { push(.comments(item)) } label: { Label("Comments", systemImage: "bubble.left.and.bubble.right") }
                        }
                        Button { readLater(item) } label: { Label("Read later", systemImage: "book") }
                    }
            }
        }
        .listStyle(.plain)
        .otterTheme()
        .searchable(text: $query, prompt: "Search \(currentTitle)")
        .overlay {
            if !items.isEmpty, shownItems.isEmpty {
                ContentUnavailableView.search(text: query)
            } else if items.isEmpty {
                if store.refreshing.contains(current) {
                    ProgressView()
                } else if let error = store.errorsBySource[current], selectedSource != nil {
                    ContentUnavailableView("Couldn't load", systemImage: "exclamationmark.triangle", description: Text(error))
                } else {
                    ContentUnavailableView(
                        current == "starred" ? "Nothing starred" : "Nothing here yet",
                        systemImage: current == "starred" ? "star" : "newspaper",
                        description: Text(current == "starred" ? "Swipe a story to star it." : "Pull to refresh.")
                    )
                }
            }
        }
        .refreshable {
            if let source = selectedSource { await store.refresh(source) } else { await store.refreshAll() }
        }
    }

    /// Ignores a second tap on the same story while the first is still opening.
    private func push(_ destination: FeedDestination) {
        if path.last != destination { path.append(destination) }
    }

    /// Discussion-only posts (Ask HN, Lobsters text posts) open their thread.
    /// Anything else opens in the reader when signed in, else the browser.
    private func open(_ item: FeedItem) {
        store.markRead(item)
        guard let url = item.linkURL else { return }

        if item.commentsRef != nil, item.url == item.commentsURL {
            push(.comments(item))
        } else if openInReader, model.isSignedIn, ["http", "https"].contains(url.scheme ?? "") {
            push(.reader(item))
        } else {
            openURL(url)
        }
    }

    /// The signup moment. Feeds never needed an account; saving does.
    private func readLater(_ item: FeedItem) {
        guard model.isSignedIn else {
            model.isSignInPresented = true
            return
        }
        guard let url = item.url else { return }
        store.markRead(item)
        Task {
            do {
                try await reading.save(url: url)
                message = "Saved to Read later."
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

/// Pick the folders one feed is in. A feed can be in several.
private struct FeedFoldersSheet: View {
    let subscriptionID: String
    @ObservedObject private var store = FeedStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var isNaming = false
    @State private var newName = ""

    private var subscription: FeedSubscription? {
        store.subscriptions.first { $0.id == subscriptionID }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.folders, id: \.self) { folder in
                    let isIn = subscription?.folders.contains(folder) ?? false
                    Button {
                        toggle(folder)
                    } label: {
                        HStack {
                            Label(folder, systemImage: "folder")
                            Spacer()
                            if isIn { Image(systemName: "checkmark") }
                        }
                    }
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(isIn ? .isSelected : [])
                }
                Button {
                    isNaming = true
                } label: {
                    Label("New folder…", systemImage: "plus")
                }
            }
            .navigationTitle(subscription?.title ?? "Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("New folder", isPresented: $isNaming) {
                TextField("Name", text: $newName)
                Button("Add") {
                    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    newName = ""
                    if !name.isEmpty { toggle(name) }
                }
                Button("Cancel", role: .cancel) { newName = "" }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func toggle(_ folder: String) {
        guard let subscription else { return }
        var folders = subscription.folders
        if let index = folders.firstIndex(of: folder) { folders.remove(at: index) } else { folders.append(folder) }
        store.setFolders(folders, for: subscription)
    }
}

/// The feed tree: built-ins, then folders as submenus, then loose feeds.
///
/// Equatable on its inputs, so the menu is left alone while feeds refresh and
/// only redraws when the feed list or the selection changes.
private struct FeedSourceMenu: View, Equatable {
    let menu: FeedMenu
    let current: String
    let title: String
    let onPick: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.menu == rhs.menu && lhs.current == rhs.current && lhs.title == rhs.title
    }

    var body: some View {
        Menu {
            Section {
                ForEach(menu.builtIn) { pick($0.id, $0.title, systemImage: "newspaper") }
                pick("starred", "Starred", systemImage: "star")
            }

            if menu.hasSubscriptions {
                Section {
                    pick("all", "All feeds", systemImage: "tray.full")

                    ForEach(menu.folders) { folder in
                        Menu {
                            pick("folder:\(folder.name)", "All in \(folder.name)", systemImage: "tray.full")
                            Divider()
                            ForEach(folder.feeds) { pick($0.id, $0.title, systemImage: "dot.radiowaves.up.forward") }
                        } label: {
                            Label(folder.name, systemImage: "folder")
                        }
                    }

                    ForEach(menu.loose) { pick($0.id, $0.title, systemImage: "dot.radiowaves.up.forward") }
                }
            }
        } label: {
            Label(title, systemImage: "line.3.horizontal")
        }
        .accessibilityLabel("Choose feed")
    }

    private func pick(_ id: String, _ title: String, systemImage: String) -> some View {
        Button {
            onPick(id)
        } label: {
            Label(title, systemImage: current == id ? "checkmark" : systemImage)
        }
    }
}

struct FeedRow: View {
    let item: FeedItem
    let isRead: Bool
    let isStarred: Bool
    /// Shown in merged views, where stories come from several feeds.
    var sourceTitle: String?
    let onComments: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.body.weight(isRead ? .regular : .medium))
                    .foregroundStyle(isRead ? .secondary : .primary)
                    .lineLimit(3)

                if let summary = item.summary, !summary.isEmpty, item.commentsRef == nil {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                HStack(spacing: 6) {
                    if isStarred {
                        Image(systemName: "star.fill").foregroundStyle(.yellow)
                    }
                    Text([sourceTitle, item.meta].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            FeedThumbnail(page: item.linkURL)

            if item.commentsRef != nil {
                // Comments open natively; the row itself opens the link.
                Button(action: onComments) {
                    VStack(spacing: 2) {
                        Image(systemName: "bubble.left.and.bubble.right")
                        Text("\(item.commentCount ?? 0)")
                            .font(.caption2)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }
}
