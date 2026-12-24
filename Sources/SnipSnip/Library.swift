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
    /// Goes up each time Find is chosen, to move the cursor to the search field.
    var searchRequests = 0
    var problem: String?

    private(set) var snippets: [Snippet] = []
    private(set) var folders: [Folder] = []
    private(set) var total = 0
    private(set) var isLoaded = false
    private(set) var copiedID: Snippet.ID?
    /// Moves forward so that "2 min. ago" stays true.
    private(set) var now = Date.now

    @ObservationIgnored private var copiedReset: Task<Void, Never>?
    /// Shared by the library window and the drawer.
    private static let previews = {
        let cache = NSCache<NSUUID, CardPreview>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    init(store: SnippetStore, section: Section = .all) {
        self.store = store
        self.section = section
    }

    /// Catches up with the time and with changes made outside the app.
    func refresh() {
        now = .now
        try? store.checkForOutsideChanges()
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

    func addFolder(name: String, color: FolderColor) -> Folder? {
        do { return try store.addFolder(name: name, color: color) } catch {
            problem = error.localizedDescription
            return nil
        }
    }

    func update(_ folder: Folder, name: String, color: FolderColor) {
        do { try store.updateFolder(folder.id, name: name, color: color) } catch { problem = error.localizedDescription }
    }

    func delete(_ folder: Folder) {
        do { try store.deleteFolder(folder.id) } catch { problem = error.localizedDescription }
    }

    func move(_ ids: [Snippet.ID], to folder: Folder.ID?) {
        do { try store.move(ids, to: folder) } catch { problem = error.localizedDescription }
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
        if !snippets.isEmpty { move(snippets, to: folder) }
        await add(files, folder: folder)
    }

    // MARK: Snippets

    func add(_ contents: [ClipContent], title: String? = nil, folder: Folder.ID? = nil) async {
        await report {
            for content in contents { try await Self.save(content, title: title, folder: folder, in: store) }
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
        await report {
            try store.delete(snippet.id)
            Self.previews.removeObject(forKey: snippet.id as NSUUID)
        }
    }

    func cachedPreview(of id: Snippet.ID) -> CardPreview? { Self.previews.object(forKey: id as NSUUID) }

    func preview(of id: Snippet.ID) async -> CardPreview? {
        if let cached = cachedPreview(of: id) { return cached }
        guard let preview = try? await Self.loadPreview(of: id, from: store) else { return nil }
        Self.previews.setObject(preview, forKey: id as NSUUID, cost: preview.cost)
        return preview
    }

    @discardableResult
    private func report(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
            return true
        } catch is CancellationError {} catch { problem = error.localizedDescription }
        return false
    }

    // MARK: Off the main thread, so the window never waits for a large file

    @concurrent private static func save(
        _ content: ClipContent, title: String?, folder: Folder.ID?, in store: SnippetStore
    ) async throws {
        try store.add(content, title: title, folder: folder)
    }

    @concurrent private static func load(_ id: Snippet.ID, from store: SnippetStore) async throws -> ClipContent {
        try store.content(of: id)
    }

    @concurrent private static func loadPreview(of id: Snippet.ID, from store: SnippetStore) async throws -> CardPreview {
        CardPreview(try store.preview(of: id))
    }
}

/// A preview decoded and ready to draw.
nonisolated final class CardPreview: Sendable {
    let image: CGImage?
    let details: SnippetPreview

    init(_ preview: SnippetPreview) {
        details = preview
        image = preview.image.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
    }

    var cost: Int { 1024 + (image.map { $0.bytesPerRow * $0.height } ?? 0) }
}
