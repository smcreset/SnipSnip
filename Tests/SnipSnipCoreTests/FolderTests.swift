import Foundation
import Testing
@testable import SnipSnipCore

final class FolderTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SnipSnipTests-\(UUID().uuidString)")
    let store: SnippetStore

    init() throws { store = try SnippetStore(folder: folder) }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func add(_ text: String, to folder: Folder.ID? = nil) throws -> Snippet { try store.add(ClipContent(text: text), folder: folder) }

    @Test func foldersKeepTheirNameColorAndOrder() throws {
        try store.addFolder(name: "  Work ", color: .blue)
        try store.addFolder(name: "Älgar & \"quotes\"; DROP", color: .teal)
        try store.addFolder(name: " ", color: .pink)
        let folders = try SnippetStore(folder: folder).folders()
        #expect(folders.map(\.name) == ["Work", "Älgar & \"quotes\"; DROP", "Untitled folder"])
        #expect(folders.map(\.color) == [.blue, .teal, .pink])
    }

    @Test func snippetsMoveInBetweenAndOut() throws {
        let work = try store.addFolder(name: "Work", color: .blue), home = try store.addFolder(name: "Home", color: .green)
        let first = try add("one", to: work.id), second = try add("two")
        #expect(first.folderID == work.id)
        #expect(try store.snippets(SnippetQuery(folder: work.id)).map(\.id) == [first.id])

        try store.move([first.id, second.id], to: home.id)
        #expect(try store.folders().map(\.count) == [0, 2])
        #expect(try store.snippets(SnippetQuery(folder: home.id)).map(\.title) == ["two", "one"])

        try store.move([first.id], to: nil)
        #expect(try store.folders().map(\.count) == [0, 1])
        #expect(try store.snippets().count == 2)
        #expect(try store.snippets().last?.folderID == nil)
    }

    @Test func foldersCombineWithSearchAndFilters() throws {
        let work = try store.addFolder(name: "Work", color: .blue)
        _ = try add("red apple", to: work.id)
        _ = try add("red brick")
        #expect(try store.snippets(SnippetQuery(folder: work.id, search: "red")).map(\.title) == ["red apple"])
        #expect(try store.snippets(SnippetQuery(folder: work.id, kind: .image)).isEmpty)
    }

    @Test func deletingAFolderKeepsItsSnippets() throws {
        let work = try store.addFolder(name: "Work", color: .blue)
        let snippet = try add("keep", to: work.id)
        try store.deleteFolder(work.id)
        #expect(try store.folders().isEmpty)
        #expect(try store.snippets().map(\.id) == [snippet.id])
        #expect(try store.snippets().first?.folderID == nil)
        #expect(try store.content(of: snippet.id).plainText == "keep")
    }

    @Test func foldersCanBeRenamedAndRecolored() throws {
        let work = try store.addFolder(name: "Work", color: .blue)
        let snippet = try add("x", to: work.id)
        try store.updateFolder(work.id, name: "Office", color: .red)
        let changed = try #require(try store.folders().first)
        #expect(changed.id == work.id && changed.name == "Office" && changed.color == .red && changed.count == 1)
        #expect(try store.snippets(SnippetQuery(folder: work.id)).map(\.id) == [snippet.id])
    }

    @Test func missingFoldersAreRefusedAndChangeNothing() throws {
        let work = try store.addFolder(name: "Work", color: .blue)
        let snippet = try add("x", to: work.id)
        #expect(throws: SnippetError.folderNotFound) { try self.store.move([snippet.id], to: UUID()) }
        #expect(throws: SnippetError.folderNotFound) { try self.add("y", to: UUID()) }
        #expect(throws: SnippetError.folderNotFound) { try self.store.deleteFolder(UUID()) }
        #expect(throws: SnippetError.folderNotFound) { try self.store.updateFolder(UUID(), name: "x", color: .red) }
        // One snippet that is gone stops the whole move.
        #expect(throws: SnippetError.notFound) { try self.store.move([snippet.id, UUID()], to: nil) }
        #expect(try store.snippets().map(\.folderID) == [work.id])
    }

    @Test func listsAndCountsUpdateWhenSnippetsMove() async throws {
        let work = try store.addFolder(name: "Work", color: .blue)
        let snippet = try add("x")
        var folders = store.folderUpdates().makeAsyncIterator()
        var contents = store.updates(SnippetQuery(folder: work.id)).makeAsyncIterator()
        #expect(try await folders.next()?.map(\.count) == [0])
        #expect(try await contents.next()?.count == 0)
        try store.move([snippet.id], to: work.id)
        #expect(try await folders.next()?.map(\.count) == [1])
        #expect(try await contents.next()?.map(\.id) == [snippet.id])
        try store.deleteFolder(work.id)
        #expect(try await folders.next()?.isEmpty == true)
        #expect(try await contents.next()?.isEmpty == true)
    }
}
