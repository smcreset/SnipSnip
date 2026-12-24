import Foundation
import GRDB

/// Saves snippets in a SQLite database, with files and large data beside it on disk.
/// Safe to use from any thread. Call it off the main thread when adding large files.
public final class SnippetStore: Sendable {
    /// SQLite reads data below about 100 KB faster than the file system does, and files win above it.
    static let largestInlineSize = 100_000
    private static let longestStoredText = 100_000
    private static let previewTextLength = 400

    private let database: DatabasePool
    private let filesFolder: URL
    private let outgoingFolder: URL

    public static var defaultFolder: URL { .applicationSupportDirectory.appending(path: "SnipSnip") }

    public init(folder: URL = SnippetStore.defaultFolder) throws {
        filesFolder = folder.appending(path: "Files")
        outgoingFolder = folder.appending(path: "Outgoing")
        // Snippets can be private, so only this user can open the folder.
        for url in [folder, filesFolder, outgoingFolder] {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        database = try DatabasePool(path: folder.appending(path: "Snippets.sqlite").path)
        try Self.migrator.migrate(database)
    }

    private static var migrator: DatabaseMigrator {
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
        return migrator
    }

    // MARK: Adding

    @discardableResult
    public func add(_ content: ClipContent, title: String? = nil, folder folderID: Folder.ID? = nil, at date: Date = .now) throws -> Snippet {
        let id = UUID()
        let folder = folder(for: id)
        do {
            // Files are saved before the database refers to them, so an interruption can leave
            // an unused file behind but never a snippet with its content missing.
            let rows = try save(content, in: folder)
            let preview = SnippetPreview(of: content)
            let text = content.plainText.map { String($0.prefix(Self.longestStoredText)) }
            let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let snippet = Snippet(
                id: id,
                title: title.isEmpty ? content.defaultTitle : title,
                kind: content.kind,
                text: text.map { String($0.prefix(Self.previewTextLength)) },
                byteCount: rows.reduce(0) { $0 + $1.size },
                createdAt: date,
                folderID: folderID)
            try database.write { db in
                if let folderID { try Self.requireFolder(folderID, in: db) }
                try db.execute(
                    sql: "INSERT INTO snippet (id, title, kind, text, byteCount, createdAt, folderId) VALUES (?, ?, ?, ?, ?, ?, ?)",
                    arguments: [id.uuidString, snippet.title, snippet.kind.rawValue, text,
                                snippet.byteCount, date.timeIntervalSinceReferenceDate, folderID?.uuidString])
                for row in rows {
                    try db.execute(
                        sql: "INSERT INTO representation (snippetId, itemIndex, type, data, path) VALUES (?, ?, ?, ?, ?)",
                        arguments: [id.uuidString, row.itemIndex, row.type, row.data, row.path])
                }
                try Self.save(preview, for: id, in: db)
            }
            return snippet
        } catch {
            try? FileManager.default.removeItem(at: folder)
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
                try files.createDirectory(at: itemFolder, withIntermediateDirectories: true)
                let copy = itemFolder.appending(path: source.lastPathComponent)
                // Resolve aliases first, or only the link would be saved.
                try files.copyItem(at: source.resolvingSymlinksInPath(), to: copy)
                rows.append(Row(itemIndex: index, path: "\(index)/\(source.lastPathComponent)", size: Self.size(of: copy)))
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
    public func checkForOutsideChanges() throws {
        try database.write { try $0.notifyChanges(in: .fullDatabase) }
    }

    private static func fetch(_ query: SnippetQuery, in db: Database) throws -> [Snippet] {
        var conditions: [String] = []
        var arguments: StatementArguments = [previewTextLength]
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
        if let pattern = FTS5Pattern(matchingAllPrefixesIn: search) {
            conditions.append("rowid IN (SELECT rowid FROM snippetSearch WHERE snippetSearch MATCH ?)")
            arguments += [pattern]
        } else if !search.isEmpty {
            // Only symbols, which the index leaves out.
            conditions.append("(instr(title, ?) OR instr(text, ?))")
            arguments += [search, search]
        }
        let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        return try GRDB.Row.fetchAll(db, sql: """
            SELECT id, title, kind, substr(text, 1, ?) AS text, byteCount, createdAt, folderId
            FROM snippet \(filter) ORDER BY createdAt DESC, rowid DESC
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
        var lastIndex: Int?
        for row in rows {
            let stored = try row.path.map { path -> URL in
                let url = folder(for: id).appending(path: path)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw SnippetError.fileMissing(url.lastPathComponent)
                }
                return url
            }
            guard let type = row.type else {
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
            let data = try stored.map { try Data(contentsOf: $0, options: .mappedIfSafe) } ?? row.data ?? Data()
            let representation = ClipContent.Representation(type: type, data: data)
            if lastIndex == row.itemIndex, case .data(let existing) = items.last {
                items[items.count - 1] = .data(existing + [representation])
            } else {
                items.append(.data([representation]))
            }
            lastIndex = row.itemIndex
        }
        return try ClipContent(items: items)
    }

    /// Runs only when the clipboard is about to be replaced, so a file that is still on it is safe.
    private func removeOldOutgoingFiles() {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: outgoingFolder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for folder in folders {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate
            if let created, created < .now.addingTimeInterval(-86_400) {
                try? FileManager.default.removeItem(at: folder)
            }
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
        let saved = try database.read { db in
            try GRDB.Row.fetchOne(db, sql: "SELECT * FROM preview WHERE snippetId = ?", arguments: [id.uuidString]).map { row in
                var preview = SnippetPreview()
                preview.image = row["image"]
                preview.pageCount = row["pageCount"]
                preview.duration = row["duration"]
                preview.levels = (row["levels"] as Data? ?? Data()).map { Double($0) / 255 }
                return preview
            }
        }
        if let saved { return saved }
        let preview = SnippetPreview(of: try load(id, filesInto: nil))
        try database.write { try Self.save(preview, for: id, in: $0) }
        return preview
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
        try? FileManager.default.removeItem(at: folder(for: id))
    }

    private func folder(for id: Snippet.ID) -> URL { filesFolder.appending(path: id.uuidString) }
}
