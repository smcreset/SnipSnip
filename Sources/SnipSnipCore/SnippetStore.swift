import Foundation
import GRDB
import Synchronization

/// Saves snippets in a SQLite database, with files and large data beside it on disk.
/// Safe to use from any thread. Call it off the main thread when adding large files.
public final class SnippetStore: Sendable {
    /// SQLite reads data below about 100 KB faster than the file system does, and files win above it.
    static let largestInlineSize = 100_000
    private static let longestStoredText = 100_000
    private static let previewTextLength = 400

    private static let containsFolded = DatabaseFunction("containsFolded", argumentCount: 2, pure: true) { values in
        guard let haystack = String.fromDatabaseValue(values[0]),
              let needle = String.fromDatabaseValue(values[1]) else { return false }
        return haystack.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private let database: DatabasePool
    private let filesFolder: URL
    private let outgoingFolder: URL
    private let lastDataVersion = Mutex<Int?>(nil)

    public static var defaultFolder: URL { .applicationSupportDirectory.appending(path: "SnipSnip") }

    public init(folder: URL = SnippetStore.defaultFolder) throws {
        filesFolder = folder.appending(path: "Files")
        outgoingFolder = folder.appending(path: "Outgoing")
        // Snippets can be private, so only this user can open the folder.
        for url in [folder, filesFolder, outgoingFolder] {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var configuration = Configuration()
        configuration.prepareDatabase { db in db.add(function: Self.containsFolded) }
        database = try DatabasePool(path: folder.appending(path: "Snippets.sqlite").path, configuration: configuration)
        try Self.migrator.migrate(database)
        let version = try database.writeWithoutTransaction { try Int.fetchOne($0, sql: "PRAGMA data_version") }
        lastDataVersion.withLock { $0 = version }
        removeOldOutgoingFiles()
        removeOrphanedSnippetFolders()
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        // Never edit a migration that has shipped; add another one.
        migrator.registerMigration("v1") { db in
            try db.create(table: "snippet") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("text", .text)
                t.column("byteCount", .integer).notNull()
                t.column("createdAt", .double).notNull().indexed()
            }
            try db.create(table: "representation") { t in
                t.autoIncrementedPrimaryKey("id")
                t.belongsTo("snippet", onDelete: .cascade).notNull()
                t.column("itemIndex", .integer).notNull()
                t.column("type", .text) // null for a file
                t.column("data", .blob) // null when it is stored on disk
                t.column("path", .text) // inside the snippet's own folder
            }
        }
        migrator.registerMigration("v2") { db in
            // The index refers to snippets by SQLite's hidden rowid, which VACUUM may renumber.
            // Rebuild the index if this database is ever vacuumed.
            try db.create(virtualTable: "snippetSearch", using: FTS5()) { t in
                t.synchronize(withTable: "snippet")
                t.tokenizer = .unicode61()
                t.column("title")
                t.column("text")
            }
            try db.create(table: "preview") { t in
                t.primaryKey("snippetId", .text).references("snippet", onDelete: .cascade)
                t.column("image", .blob)
                t.column("pageCount", .integer)
                t.column("duration", .double)
                t.column("levels", .blob)
            }
        }
        migrator.registerMigration("v3") { db in
            try db.create(table: "folder") { t in
                t.primaryKey("id", .text)
                t.column("name", .text).notNull()
                t.column("color", .text).notNull()
                t.column("createdAt", .double).notNull()
            }
            try db.alter(table: "snippet") { t in
                t.add(column: "folderId", .text).references("folder", onDelete: .setNull)
            }
            try db.create(index: "snippet_on_folderId", on: "snippet", columns: ["folderId"])
        }
        // Keep the default deferred foreign key checks: with foreign keys on, dropping the old
        // snippet table would also delete every representation and preview.
        migrator.registerMigration("v4") { db in
            // Put previewText ahead of the full 100 KB text column (placed last) so list queries
            // never traverse overflow pages to read byteCount, createdAt, folderId, or previewText.
            if try db.tableExists("snippetSearch") {
                try db.dropFTS5SynchronizationTriggers(forTable: "snippetSearch")
                try db.drop(table: "snippetSearch")
            }
            try db.create(table: "new_snippet") { t in
                t.primaryKey("id", .text)
                t.column("title", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("byteCount", .integer).notNull()
                t.column("createdAt", .double).notNull()
                t.column("folderId", .text).references("folder", onDelete: .setNull)
                t.column("previewText", .text)
                t.column("text", .text)
            }
            try db.execute(
                sql: """
                    INSERT INTO new_snippet (rowid, id, title, kind, byteCount, createdAt, folderId, previewText, text)
                    SELECT rowid, id, title, kind, byteCount, createdAt, folderId, substr(text, 1, ?), text FROM snippet
                    """,
                arguments: [previewTextLength])
            try db.drop(table: "snippet")
            try db.rename(table: "new_snippet", to: "snippet")
            try db.create(index: "snippet_on_createdAt", on: "snippet", columns: ["createdAt"])
            try db.create(index: "snippet_on_folderId", on: "snippet", columns: ["folderId"])
            try db.create(virtualTable: "snippetSearch", using: FTS5()) { t in
                t.synchronize(withTable: "snippet")
                t.tokenizer = .unicode61()
                t.column("title")
                t.column("text")
            }
        }
        return migrator
    }

    // MARK: Adding

    @discardableResult
    public func add(
        _ content: ClipContent, title: String? = nil, folder folderID: Folder.ID? = nil,
        preview: SnippetPreview? = nil, at date: Date = .now
    ) throws -> Snippet {
        try add([content], title: title, folder: folderID, preview: preview, at: date)[0]
    }

    @discardableResult
    public func add(
        _ contents: [ClipContent], title: String? = nil, folder folderID: Folder.ID? = nil,
        preview: SnippetPreview? = nil, at date: Date = .now
    ) throws -> [Snippet] {
        guard !contents.isEmpty else { return [] }
        struct Prepared {
            var snippet: Snippet
            var fullText: String?
            var rows: [Row]
            var preview: SnippetPreview?
            var folder: URL
        }
        var prepared: [Prepared] = []
        prepared.reserveCapacity(contents.count)
        do {
            let customTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            for (offset, content) in contents.enumerated() {
                let id = UUID()
                let snippetFolder = folder(for: id)
                prepared.append(Prepared(
                    snippet: Snippet(id: id, title: "", kind: .other, text: nil, byteCount: 0, createdAt: date, folderID: folderID),
                    fullText: nil, rows: [], preview: nil, folder: snippetFolder))
                // Files are saved before the database refers to them, so an interruption can leave
                // an unused file behind but never a snippet with its content missing.
                let rows = try save(content, in: snippetFolder)
                let description = content.describe(maxTextLength: Self.longestStoredText)
                let resolvedTitle = (contents.count == 1 && !customTitle.isEmpty) ? customTitle : description.title
                let previewText = description.plainText.map { String($0.prefix(Self.previewTextLength)) }
                let itemPreview: SnippetPreview? = if description.kind == .text || description.kind == .other {
                    nil
                } else if contents.count == 1, let preview {
                    preview
                } else {
                    SnippetPreview(of: content)
                }
                let itemDate = contents.count == 1 ? date : date.addingTimeInterval(Double(offset) * 0.000_001)
                prepared[prepared.count - 1] = Prepared(
                    snippet: Snippet(
                        id: id,
                        title: resolvedTitle,
                        kind: description.kind,
                        text: previewText,
                        byteCount: rows.reduce(0) { $0 + $1.size },
                        createdAt: itemDate,
                        folderID: folderID),
                    fullText: description.plainText,
                    rows: rows,
                    preview: itemPreview,
                    folder: snippetFolder)
            }
            try database.write { db in
                if let folderID { try Self.requireFolder(folderID, in: db) }
                for item in prepared {
                    let snippet = item.snippet
                    try db.execute(
                        sql: """
                            INSERT INTO snippet (id, title, kind, byteCount, createdAt, folderId, previewText, text)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                        arguments: [snippet.id.uuidString, snippet.title, snippet.kind.rawValue, snippet.byteCount,
                                    snippet.createdAt.timeIntervalSinceReferenceDate, folderID?.uuidString,
                                    snippet.text, item.fullText])
                    for row in item.rows {
                        try db.execute(
                            sql: "INSERT INTO representation (snippetId, itemIndex, type, data, path) VALUES (?, ?, ?, ?, ?)",
                            arguments: [snippet.id.uuidString, row.itemIndex, row.type, row.data, row.path])
                    }
                    if let itemPreview = item.preview {
                        try Self.save(itemPreview, for: snippet.id, in: db)
                    }
                }
            }
            return prepared.map(\.snippet)
        } catch {
            for item in prepared { Self.forceRemove(item.folder) }
            throw error
        }
    }

    private struct Row {
        var itemIndex: Int
        var type: String?
        var data: Data?
        var path: String?
        var size: Int
    }

    private func save(_ content: ClipContent, in folder: URL) throws -> [Row] {
        let files = FileManager.default
        var rows: [Row] = []
        for (index, item) in content.items.enumerated() {
            let itemFolder = folder.appending(path: "\(index)")
            switch item {
            case .file(let source):
                let resolved = ClipContent.resolveFile(source)
                try files.createDirectory(at: itemFolder, withIntermediateDirectories: true)
                let copy = itemFolder.appending(path: resolved.lastPathComponent)
                try files.copyItem(at: resolved, to: copy)
                rows.append(Row(itemIndex: index, path: "\(index)/\(resolved.lastPathComponent)", size: Self.size(of: copy)))
            case .data(let representations):
                for (number, representation) in representations.enumerated() {
                    var row = Row(itemIndex: index, type: representation.type, size: representation.data.count)
                    if representation.data.count <= Self.largestInlineSize {
                        row.data = representation.data
                    } else {
                        try files.createDirectory(at: itemFolder, withIntermediateDirectories: true)
                        try representation.data.write(to: itemFolder.appending(path: "\(number).data"))
                        row.path = "\(index)/\(number).data"
                    }
                    rows.append(row)
                }
            }
        }
        return rows
    }

    private static func size(of url: URL) -> Int {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return 0 }
        guard values.isDirectory == true else { return values.fileSize ?? 0 }
        let contents = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
        return contents?.reduce(0) { total, item in
            total + ((try? (item as? URL)?.resourceValues(forKeys: keys))?.fileSize ?? 0)
        } ?? 0
    }

    // MARK: Reading

    /// Newest first.
    public func snippets(_ query: SnippetQuery = SnippetQuery()) throws -> [Snippet] {
        try database.read { try Self.fetch(query, in: $0) }
    }

    /// The matching snippets now, and again each time they change.
    public func updates(_ query: SnippetQuery) -> some AsyncSequence<[Snippet], any Error> {
        ValueObservation.tracking { try Self.fetch(query, in: $0) }.removeDuplicates().values(in: database)
    }

    /// The total number of snippets now, and again each time it changes.
    public func countUpdates() -> some AsyncSequence<Int, any Error> {
        ValueObservation.tracking { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM snippet") ?? 0 }
            .removeDuplicates().values(in: database)
    }

    /// SQLite doesn't announce changes made by another program, such as the `snip` command.
    /// Checks SQLite's `PRAGMA data_version` first so idle checks avoid starting transactions or rerunning queries.
    public func checkForOutsideChanges() throws {
        try database.writeWithoutTransaction { db in
            let current = try Int.fetchOne(db, sql: "PRAGMA data_version")
            let changed = lastDataVersion.withLock { previous in
                defer { previous = current }
                return previous != nil && current != previous
            }
            guard changed else { return }
            try db.inTransaction {
                try db.notifyChanges(in: .fullDatabase)
                return .commit
            }
        }
    }

    private static func fetch(_ query: SnippetQuery, in db: Database) throws -> [Snippet] {
        var conditions: [String] = []
        var arguments: StatementArguments = []
        if query.recentsOnly {
            conditions.append("rowid IN (SELECT rowid FROM snippet ORDER BY createdAt DESC, rowid DESC LIMIT ?)")
            arguments += [SnippetQuery.recentCount]
        }
        if let folder = query.folder {
            conditions.append("folderId = ?")
            arguments += [folder.uuidString]
        }
        if let kind = query.kind {
            conditions.append("kind = ?")
            arguments += [kind.rawValue]
        }
        let search = query.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty {
            let pattern = FTS5Pattern(matchingAllPrefixesIn: search)
            if let pattern {
                conditions.append("rowid IN (SELECT rowid FROM snippetSearch WHERE snippetSearch MATCH ?)")
                arguments += [pattern]
            }
            let symbolTokens = search.split(whereSeparator: \.isWhitespace).filter { token in
                token.contains { !$0.isLetter && !$0.isNumber }
            }
            if !symbolTokens.isEmpty {
                for token in symbolTokens {
                    let needle = String(token)
                    if needle.contains(where: \.isLetter) {
                        conditions.append("(containsFolded(title, ?) OR containsFolded(text, ?))")
                    } else {
                        conditions.append("(instr(title, ?) > 0 OR instr(text, ?) > 0)")
                    }
                    arguments += [needle, needle]
                }
            } else if pattern == nil {
                conditions.append("(instr(title, ?) > 0 OR instr(text, ?) > 0)")
                arguments += [search, search]
            }
        }
        let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        var paging = ""
        if let limit = query.limit {
            paging = " LIMIT ? OFFSET ?"
            arguments += [limit, max(0, query.offset)]
        } else if query.offset > 0 {
            paging = " LIMIT -1 OFFSET ?"
            arguments += [query.offset]
        }
        return try GRDB.Row.fetchAll(db, sql: """
            SELECT id, title, kind, previewText AS text, byteCount, createdAt, folderId
            FROM snippet \(filter) ORDER BY createdAt DESC, rowid DESC\(paging)
            """, arguments: arguments).compactMap(Self.snippet)
    }

    private static func snippet(_ row: GRDB.Row) -> Snippet? {
        guard let id = UUID(uuidString: row["id"]) else { return nil }
        return Snippet(
            id: id, title: row["title"], kind: SnippetKind(rawValue: row["kind"]) ?? .other,
            text: row["text"], byteCount: row["byteCount"],
            createdAt: Date(timeIntervalSinceReferenceDate: row["createdAt"]),
            folderID: (row["folderId"] as String?).flatMap(UUID.init))
    }

    /// The content to put on the clipboard. Files are handed out as fresh copies, so an app
    /// that moves or edits what was pasted can't change the saved original.
    public func content(of id: Snippet.ID) throws -> ClipContent {
        removeOldOutgoingFiles()
        return try load(id, filesInto: outgoingFolder.appending(path: UUID().uuidString))
    }

    /// - Parameter outgoing: Where to put copies of files, or nil to refer to the saved ones.
    private func load(_ id: Snippet.ID, filesInto outgoing: URL?) throws -> ClipContent {
        let rows = try database.read { db in
            try GRDB.Row.fetchAll(
                db, sql: "SELECT itemIndex, type, data, path FROM representation WHERE snippetId = ? ORDER BY id",
                arguments: [id.uuidString]
            ).map { Row(itemIndex: $0["itemIndex"], type: $0["type"], data: $0["data"], path: $0["path"], size: 0) }
        }
        guard !rows.isEmpty else { throw SnippetError.notFound }

        var items: [ClipContent.Item] = []
        var currentRepresentations: [ClipContent.Representation] = []
        var lastIndex: Int?
        func flushRepresentations() {
            if !currentRepresentations.isEmpty {
                items.append(.data(currentRepresentations))
                currentRepresentations.removeAll(keepingCapacity: true)
            }
        }
        do {
            for row in rows {
                let stored = try row.path.map { path -> URL in
                    let url = folder(for: id).appending(path: path)
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        throw SnippetError.fileMissing(url.lastPathComponent)
                    }
                    return url
                }
                guard let type = row.type else {
                    flushRepresentations()
                    guard let stored else { throw SnippetError.notFound }
                    lastIndex = row.itemIndex
                    guard let outgoing else {
                        items.append(.file(stored))
                        continue
                    }
                    let folder = outgoing.appending(path: "\(row.itemIndex)")
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let copy = folder.appending(path: stored.lastPathComponent)
                    try FileManager.default.copyItem(at: stored, to: copy)
                    items.append(.file(copy))
                    continue
                }
                if lastIndex != row.itemIndex { flushRepresentations() }
                let data = try stored.map { try Data(contentsOf: $0, options: .mappedIfSafe) } ?? row.data ?? Data()
                currentRepresentations.append(ClipContent.Representation(type: type, data: data))
                lastIndex = row.itemIndex
            }
            flushRepresentations()
            return try ClipContent(items: items)
        } catch {
            if let outgoing { Self.forceRemove(outgoing) }
            throw error
        }
    }

    /// Runs on launch and when the clipboard is about to be replaced, so a file still in use is safe.
    private func removeOldOutgoingFiles() {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: outgoingFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        let cutoff = Date.now.addingTimeInterval(-86_400)
        for folder in folders {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            if let created, created < cutoff {
                Self.forceRemove(folder)
            }
        }
    }

    /// Cleans up snippet file folders left behind by an interrupted add or delete in a previous session.
    private func removeOrphanedSnippetFolders() {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: filesFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        let cutoff = Date.now.addingTimeInterval(-3_600)
        let candidates = folders.filter {
            ((try? $0.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .now) < cutoff
        }
        guard !candidates.isEmpty,
              let known = try? database.read({ try Set(String.fetchAll($0, sql: "SELECT id FROM snippet")) }) else {
            return
        }
        for candidate in candidates where !known.contains(candidate.lastPathComponent) {
            Self.forceRemove(candidate)
        }
    }

    // MARK: Folders

    /// Oldest first, so folders stay where they are as more are added.
    public func folders() throws -> [Folder] { try database.read(Self.fetchFolders) }

    /// The folders now, and again each time one changes or its count does.
    public func folderUpdates() -> some AsyncSequence<[Folder], any Error> {
        ValueObservation.tracking(Self.fetchFolders).removeDuplicates().values(in: database)
    }

    private static func fetchFolders(in db: Database) throws -> [Folder] {
        try GRDB.Row.fetchAll(db, sql: """
            SELECT folder.id, name, color, COUNT(snippet.id) AS count
            FROM folder LEFT JOIN snippet ON snippet.folderId = folder.id
            GROUP BY folder.id ORDER BY folder.createdAt, folder.rowid
            """).compactMap { row in
            guard let id = UUID(uuidString: row["id"]) else { return nil }
            return Folder(id: id, name: row["name"], color: FolderColor(rawValue: row["color"]) ?? .blue, count: row["count"])
        }
    }

    @discardableResult
    public func addFolder(name: String, color: FolderColor) throws -> Folder {
        let folder = Folder(id: UUID(), name: Self.tidy(name), color: color, count: 0)
        try database.write { db in
            try db.execute(
                sql: "INSERT INTO folder (id, name, color, createdAt) VALUES (?, ?, ?, ?)",
                arguments: [folder.id.uuidString, folder.name, color.rawValue, Date.now.timeIntervalSinceReferenceDate])
        }
        return folder
    }

    public func updateFolder(_ id: Folder.ID, name: String, color: FolderColor) throws {
        try database.write { db in
            try Self.requireFolder(id, in: db)
            try db.execute(
                sql: "UPDATE folder SET name = ?, color = ? WHERE id = ?",
                arguments: [Self.tidy(name), color.rawValue, id.uuidString])
        }
    }

    /// Deletes the folder only. Its snippets stay in the library.
    public func deleteFolder(_ id: Folder.ID) throws {
        try database.write { db in
            try Self.requireFolder(id, in: db)
            try db.execute(sql: "UPDATE snippet SET folderId = NULL WHERE folderId = ?", arguments: [id.uuidString])
            try db.execute(sql: "DELETE FROM folder WHERE id = ?", arguments: [id.uuidString])
        }
    }

    /// Moves snippets into a folder, or out of any folder when it is nil.
    public func move(_ ids: [Snippet.ID], to folder: Folder.ID?) throws {
        try database.write { db in
            if let folder { try Self.requireFolder(folder, in: db) }
            for id in ids {
                try db.execute(
                    sql: "UPDATE snippet SET folderId = ? WHERE id = ?", arguments: [folder?.uuidString, id.uuidString])
                guard db.changesCount > 0 else { throw SnippetError.notFound }
            }
        }
    }

    private static func requireFolder(_ id: Folder.ID, in db: Database) throws {
        guard try Bool.fetchOne(
            db, sql: "SELECT EXISTS (SELECT 1 FROM folder WHERE id = ?)", arguments: [id.uuidString]) == true
        else { throw SnippetError.folderNotFound }
    }

    private static func tidy(_ name: String) -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Untitled folder" : name
    }

    // MARK: Previews

    /// Loads the saved preview, or makes and saves it for a snippet that has none yet.
    public func preview(of id: Snippet.ID) throws -> SnippetPreview {
        enum Lookup {
            case missing
            case empty
            case saved(SnippetPreview)
            case needsGeneration
        }
        let lookup = try database.read { db -> Lookup in
            guard let rawKind = try String.fetchOne(db, sql: "SELECT kind FROM snippet WHERE id = ?", arguments: [id.uuidString]) else {
                return .missing
            }
            let kind = SnippetKind(rawValue: rawKind) ?? .other
            if kind == .text || kind == .other { return .empty }
            if let row = try GRDB.Row.fetchOne(db, sql: "SELECT * FROM preview WHERE snippetId = ?", arguments: [id.uuidString]) {
                var preview = SnippetPreview()
                preview.image = row["image"]
                preview.pageCount = row["pageCount"]
                preview.duration = row["duration"]
                preview.levels = (row["levels"] as Data? ?? Data()).map { Double($0) / 255 }
                return .saved(preview)
            }
            return .needsGeneration
        }
        switch lookup {
        case .missing:
            throw SnippetError.notFound
        case .empty:
            return SnippetPreview()
        case .saved(let saved):
            return saved
        case .needsGeneration:
            let preview = SnippetPreview(of: try load(id, filesInto: nil))
            try database.write { try Self.save(preview, for: id, in: $0) }
            return preview
        }
    }

    private static func save(_ preview: SnippetPreview, for id: Snippet.ID, in db: Database) throws {
        // A snippet deleted while its preview was being made simply isn't matched.
        try db.execute(
            sql: "INSERT OR REPLACE INTO preview (snippetId, image, pageCount, duration, levels) SELECT id, ?, ?, ?, ? FROM snippet WHERE id = ?",
            arguments: [preview.image, preview.pageCount, preview.duration,
                        Data(preview.levels.map { UInt8(($0 * 255).rounded()) }), id.uuidString])
    }

    // MARK: Deleting

    public func delete(_ id: Snippet.ID) throws {
        try database.write { db in
            try db.execute(sql: "DELETE FROM snippet WHERE id = ?", arguments: [id.uuidString])
            guard db.changesCount > 0 else { throw SnippetError.notFound }
        }
        Self.forceRemove(folder(for: id))
    }

    /// Removes a file or directory tree even when copied folders have read-only permissions.
    private static func forceRemove(_ url: URL) {
        let files = FileManager.default
        if (try? files.removeItem(at: url)) != nil { return }
        guard files.fileExists(atPath: url.path) else { return }
        makeWritable(url)
        try? files.removeItem(at: url)
    }

    private static func makeWritable(_ url: URL) {
        let files = FileManager.default
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        try? files.setAttributes([.posixPermissions: isDirectory ? 0o700 : 0o600, .immutable: false], ofItemAtPath: url.path)
        guard isDirectory,
              let children = try? files.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return
        }
        for child in children { makeWritable(child) }
    }

    private func folder(for id: Snippet.ID) -> URL { filesFolder.appending(path: id.uuidString) }
}
