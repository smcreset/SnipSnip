import AppKit
import Observation
import SnipSnipCore

/// What the library window shows and does.
@Observable
final class Library {
    enum Section: Hashable { case all, recents, folder(Folder.ID) }

    /// The folder sheet: a new folder, or one to change.
    struct FolderEdit: Identifiable {
        let id = UUID()
        var folder: Folder?
    }

    let store: SnippetStore

    var section: Section
    var kind: SnippetKind?
    var search = ""
    var isAdding = false
    var folderEdit: FolderEdit?
    /// Goes up each time Add Snippet is chosen, to reload the clipboard if the sheet is already open.
    var addRequests = 0
    /// Goes up each time Find is chosen, to move the cursor to the search field.
    var searchRequests = 0
    var problem: String?
    /// False while the menu bar drawer is closed, so it pauses duplicate database observers.
    var isActive: Bool

    private(set) var snippets: [Snippet] = []
    private(set) var folders: [Folder] = []
    private(set) var total = 0
    private(set) var isLoaded = false
    private(set) var copiedID: Snippet.ID?
    /// Moves forward so that "2 min. ago" stays true.
    private(set) var now = Date.now

    @ObservationIgnored private var copiedReset: Task<Void, Never>?
    @ObservationIgnored private var isCheckingOutsideChanges = false
    /// Shared by the library window and the drawer.
    private static let previews = {
        let cache = NSCache<NSUUID, CardPreview>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()
    private static var loadingPreviews: [Snippet.ID: Task<CardPreview, any Error>] = [:]

    init(store: SnippetStore, section: Section = .all, isActive: Bool = true) {
        self.store = store
        self.section = section
        self.isActive = isActive
    }

    func requestAddSnippet() {
        folderEdit = nil
        isAdding = true
        addRequests += 1
    }

    func requestNewFolder() {
        guard !isAdding, folderEdit == nil else { return }
        folderEdit = .init()
    }

    /// Catches up with the time and with changes made outside the app.
    func refresh(updateClock: Bool = true) {
        if updateClock { now = .now }
        guard !isCheckingOutsideChanges else { return }
        isCheckingOutsideChanges = true
        let store = store
        Task {
            defer { isCheckingOutsideChanges = false }
            try? await Self.checkOutsideChanges(in: store)
        }
    }

    func startOver(in section: Section) {
        self.section = section
        kind = nil
        search = ""
        problem = nil
        copiedID = nil
    }

    var query: SnippetQuery {
        SnippetQuery(recentsOnly: section == .recents, folder: currentFolder, kind: kind, search: search)
    }

    var currentFolder: Folder.ID? { if case .folder(let id) = section { id } else { nil } }

    var title: String {
        switch section {
        case .all: "Library"
        case .recents: "Recents"
        case .folder(let id): folder(id)?.name ?? ""
        }
    }

    func folder(_ id: Folder.ID?) -> Folder? { folders.first { $0.id == id } }

    func followSnippets() async {
        await report {
            for try await snippets in store.updates(query) {
                self.snippets = snippets
                isLoaded = true
            }
        }
    }

    func followTotal() async {
        await report { for try await total in store.countUpdates() { self.total = total } }
    }

    func followFolders() async {
        await report {
            for try await folders in store.folderUpdates() {
                self.folders = folders
                if let currentFolder, folder(currentFolder) == nil { section = .all }
            }
        }
    }

    // MARK: Folders

    func addFolder(name: String, color: FolderColor) async -> Folder? {
        var created: Folder?
        let ok = await report { created = try await Self.createFolder(name: name, color: color, in: store) }
        return ok ? created : nil
    }

    @discardableResult
    func update(_ folder: Folder, name: String, color: FolderColor) async -> Bool {
        await report { try await Self.updateFolder(folder.id, name: name, color: color, in: store) }
    }

    func delete(_ folder: Folder) async {
        await report { try await Self.removeFolder(folder.id, from: store) }
    }

    func move(_ ids: [Snippet.ID], to folder: Folder.ID?) async {
        await report { try await Self.moveSnippets(ids, to: folder, in: store) }
    }

    func drop(_ items: [FolderDrop], into folder: Folder.ID) async {
        var snippets: [Snippet.ID] = []
        var files: [ClipContent] = []
        for item in items {
            switch item {
            case .snippet(let dragged): snippets.append(dragged.id)
            case .file(let url): if url.isFileURL, let content = try? ClipContent(files: [url]) { files.append(content) }
            }
        }
        if !snippets.isEmpty { await move(snippets, to: folder) }
        if !files.isEmpty { await add(files, folder: folder) }
    }

    // MARK: Snippets

    @discardableResult
    func add(
        _ contents: [ClipContent], title: String? = nil, folder: Folder.ID? = nil,
        preparedPreview: (snippetPreview: SnippetPreview, cardPreview: CardPreview)? = nil
    ) async -> Bool {
        guard !contents.isEmpty else { return true }
        return await report {
            let saved = try await Self.save(
                contents, title: title, folder: folder,
                preview: contents.count == 1 ? preparedPreview?.snippetPreview : nil, in: store)
            if saved.count == 1, let cardPreview = preparedPreview?.cardPreview {
                Self.cachePreview(cardPreview, for: saved[0].id)
            }
        }
    }

    /// Returns whether it worked.
    @discardableResult
    func copy(_ snippet: Snippet) async -> Bool {
        await report {
            try await Self.load(snippet.id, from: store).write(to: Surroundings.pasteboard)
            copiedID = snippet.id
            copiedReset?.cancel()
            copiedReset = Task {
                try? await Task.sleep(for: .seconds(1.6))
                if !Task.isCancelled { copiedID = nil }
            }
        }
    }

    func delete(_ snippet: Snippet) async {
        let id = snippet.id
        Self.loadingPreviews.removeValue(forKey: id)?.cancel()
        Self.previews.removeObject(forKey: id as NSUUID)
        await report {
            try await Self.deleteSnippet(id, from: store)
        }
        Self.loadingPreviews.removeValue(forKey: id)?.cancel()
        Self.previews.removeObject(forKey: id as NSUUID)
    }

    private static func cachePreview(_ preview: CardPreview, for id: Snippet.ID) {
        previews.setObject(preview, forKey: id as NSUUID, cost: preview.cost)
    }

    func cachedPreview(of id: Snippet.ID) -> CardPreview? { Self.previews.object(forKey: id as NSUUID) }

    func preview(of id: Snippet.ID) async -> CardPreview? {
        if let cached = cachedPreview(of: id) { return cached }
        let task: Task<CardPreview, any Error>
        if let existing = Self.loadingPreviews[id] {
            task = existing
        } else {
            let store = store
            let created = Task { try await Self.loadPreview(of: id, from: store) }
            Self.loadingPreviews[id] = created
            task = created
        }
        let result = try? await task.value
        let isStillTracked = Self.loadingPreviews[id] == task
        if isStillTracked { Self.loadingPreviews.removeValue(forKey: id) }
        guard let preview = result, isStillTracked, !task.isCancelled else { return nil }
        Self.cachePreview(preview, for: id)
        return Task.isCancelled ? nil : preview
    }

    @discardableResult
    private func report(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            problem = nil
            return true
        } catch is CancellationError {} catch { problem = error.localizedDescription }
        return false
    }

    // MARK: Off the main thread, so the window never waits for disk or SQLite writes

    @concurrent private static func checkOutsideChanges(in store: SnippetStore) async throws {
        try store.checkForOutsideChanges()
    }

    @concurrent private static func createFolder(name: String, color: FolderColor, in store: SnippetStore) async throws -> Folder {
        try store.addFolder(name: name, color: color)
    }

    @concurrent private static func updateFolder(
        _ id: Folder.ID, name: String, color: FolderColor, in store: SnippetStore
    ) async throws {
        try store.updateFolder(id, name: name, color: color)
    }

    @concurrent private static func removeFolder(_ id: Folder.ID, from store: SnippetStore) async throws {
        try store.deleteFolder(id)
    }

    @concurrent private static func moveSnippets(
        _ ids: [Snippet.ID], to folder: Folder.ID?, in store: SnippetStore
    ) async throws {
        try store.move(ids, to: folder)
    }

    @concurrent private static func save(
        _ contents: [ClipContent], title: String?, folder: Folder.ID?, preview: SnippetPreview?, in store: SnippetStore
    ) async throws -> [Snippet] {
        try store.add(contents, title: title, folder: folder, preview: preview)
    }

    @concurrent private static func deleteSnippet(_ id: Snippet.ID, from store: SnippetStore) async throws {
        try store.delete(id)
    }

    @concurrent private static func load(_ id: Snippet.ID, from store: SnippetStore) async throws -> ClipContent {
        try store.content(of: id)
    }

    @concurrent private static func loadPreview(of id: Snippet.ID, from store: SnippetStore) async throws -> CardPreview {
        CardPreview(try store.preview(of: id))
    }
}

/// A preview decoded and ready to draw, without retaining the compressed image data.
nonisolated final class CardPreview: Sendable {
    let image: CGImage?
    let pageCount: Int?
    let duration: Double?
    let levels: [Double]

    init(_ preview: SnippetPreview) {
        pageCount = preview.pageCount
        duration = preview.duration
        levels = preview.levels
        image = preview.image.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
    }

    var cost: Int { 1024 + levels.count * 8 + (image.map { $0.bytesPerRow * $0.height } ?? 0) }
}
