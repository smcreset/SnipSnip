import AppKit
import Testing
import UniformTypeIdentifiers
@testable import SnipSnipCore

private final class DummyPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { "a.png" }
    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Each test gets its own folder and its own clipboard, never the user's.
@MainActor
final class SnippetStoreTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SnipSnipTests-\(UUID().uuidString)")
    let pasteboard = NSPasteboard.withUniqueName()
    let store: SnippetStore

    init() throws { store = try SnippetStore(folder: folder.appending(path: "Store")) }

    isolated deinit {
        pasteboard.releaseGlobally()
        try? FileManager.default.removeItem(at: folder)
    }

    func put(_ items: [[(NSPasteboard.PasteboardType, Data)]]) {
        pasteboard.clearContents()
        pasteboard.writeObjects(items.map { formats in
            let item = NSPasteboardItem()
            for (type, data) in formats { item.setData(data, forType: type) }
            return item
        })
    }

    func makeFile(_ name: String, _ data: Data = Data("hello".utf8)) throws -> URL {
        let url = folder.appending(path: name)
        try data.write(to: url)
        return url
    }

    func storedFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Store/Files").path)
    }

    /// Clipboard → store → a second clipboard, returning the type and data of every item.
    func roundTrip() throws -> [[String: Data]] {
        let snippet = try store.add(ClipContent(pasteboard: pasteboard))
        let destination = NSPasteboard.withUniqueName()
        defer { destination.releaseGlobally() }
        try store.content(of: snippet.id).write(to: destination)
        return (destination.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.map { ($0.rawValue, item.data(forType: $0) ?? Data()) })
        }
    }

    // MARK: Original formats

    @Test func formattedTextKeepsEveryFormat() throws {
        let rtf = try #require(NSAttributedString(string: "Bold", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)])
            .rtf(from: NSRange(location: 0, length: 4)))
        let custom = NSPasteboard.PasteboardType("com.example.private-format")
        put([[(.rtf, rtf), (.html, Data("<b>Bold</b>".utf8)), (.string, Data("Bold".utf8)), (custom, Data([1, 2, 0, 3]))]])

        let result = try roundTrip()
        #expect(result.count == 1)
        #expect(result.first?["public.rtf"] == rtf)
        #expect(result.first?["public.html"] == Data("<b>Bold</b>".utf8))
        #expect(result.first?["public.utf8-plain-text"] == Data("Bold".utf8))
        #expect(result.first?["com.example.private-format"] == Data([1, 2, 0, 3]))
    }

    @Test func formatOrderIsKept() throws {
        // Apps take the first format they understand, so order decides what gets pasted.
        put([[(.html, Data("<i>x</i>".utf8)), (.string, Data("x".utf8)), (.rtf, Data("{\\rtf1 x}".utf8))]])
        let original = try ClipContent(pasteboard: pasteboard)
        let snippet = try store.add(original)
        #expect(try store.content(of: snippet.id) == original)
    }

    @Test func severalItemsStaySeparate() throws {
        put([[(.string, Data("one".utf8))], [(.string, Data("two".utf8))]])
        #expect(try roundTrip().map { $0["public.utf8-plain-text"] } == [Data("one".utf8), Data("two".utf8)])
    }

    @Test(arguments: [SnippetStore.largestInlineSize, SnippetStore.largestInlineSize + 1, 5_000_000])
    func imagesOfAnySizeAreIdentical(size: Int) throws {
        let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        put([[(.png, data)]])
        #expect(try roundTrip() == [["public.png": data]])
        #expect(try storedFiles().isEmpty == (size <= SnippetStore.largestInlineSize))
    }

    // MARK: Files

    @Test func copiedFileSurvivesDeletingTheOriginal() throws {
        let file = try makeFile("Lease renewal é.pdf")
        pasteboard.clearContents()
        pasteboard.writeObjects([file as NSURL])
        let snippet = try store.add(ClipContent(pasteboard: pasteboard))
        try FileManager.default.removeItem(at: file)

        let destination = NSPasteboard.withUniqueName()
        defer { destination.releaseGlobally() }
        try store.content(of: snippet.id).write(to: destination)
        let urls = destination.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let pasted = try #require(urls?.first)
        #expect(pasted.lastPathComponent == "Lease renewal é.pdf")
        #expect(try Data(contentsOf: pasted) == Data("hello".utf8))
        #expect(snippet.kind == .pdf)
    }

    @Test func changingAPastedFileLeavesTheSnippetAlone() throws {
        let snippet = try store.add(ClipContent(files: [makeFile("note.txt")]))
        guard case .file(let first) = try store.content(of: snippet.id).items[0] else { Issue.record("not a file"); return }
        try FileManager.default.removeItem(at: first)
        guard case .file(let second) = try store.content(of: snippet.id).items[0] else { Issue.record("not a file"); return }
        #expect(try String(contentsOf: second, encoding: .utf8) == "hello")
    }

    @Test func filesWithTheSameNameAreBothKept() throws {
        try FileManager.default.createDirectory(at: folder.appending(path: "b"), withIntermediateDirectories: true)
        let files = [try makeFile("a.txt", Data("1".utf8)), try makeFile("b/a.txt", Data("2".utf8))]
        let snippet = try store.add(ClipContent(files: files))
        let contents = try store.content(of: snippet.id).items.map { item -> String in
            guard case .file(let url) = item else { return "" }
            return try String(contentsOf: url, encoding: .utf8)
        }
        #expect(contents == ["1", "2"])
        #expect(snippet.title == "a.txt and 1 more")
    }

    // MARK: Kinds and titles

    @Test func kindsMatchTheFilters() throws {
        func kind(_ types: NSPasteboard.PasteboardType...) throws -> SnippetKind {
            put([types.map { ($0, Data("x".utf8)) }])
            return try ClipContent(pasteboard: pasteboard).kind
        }
        #expect(try kind(.string) == .text)
        #expect(try kind(.png) == .image)
        #expect(try kind(.html, .tiff) == .image) // an image copied from a web page
        #expect(try kind(.string, .html, .tiff, .pdf) == .text) // spreadsheet cells
        #expect(try kind(.pdf) == .pdf)
        #expect(try kind(.sound) == .audio)
        for (name, expected) in [("a.m4a", SnippetKind.audio), ("a.wav", .audio), ("a.heic", .image), ("a.pdf", .pdf),
                                 ("a.swift", .text), ("a.zip", .other)] {
            #expect(try ClipContent(files: [makeFile(name)]).kind == expected, "\(name)")
        }
    }

    @Test func titlesComeFromTheContentUnlessGiven() throws {
        #expect(try store.add(ClipContent(text: "\n  First line\nSecond")).title == "First line")
        #expect(try store.add(ClipContent(text: "x"), title: "  Mine ").title == "Mine")
        #expect(try store.add(ClipContent(text: "x"), title: "  ").title == "x")
    }

    // MARK: Listing, deleting and failures

    @Test func newestComeFirstAndTheLimitWorks() throws {
        for number in 1...12 {
            try store.add(ClipContent(text: "\(number)"), at: Date(timeIntervalSince1970: Double(number)))
        }
        #expect(try store.snippets(SnippetQuery(recentsOnly: true)).map(\.title) == (3...12).reversed().map(String.init))
        #expect(try store.snippets().count == 12)
    }

    @Test func snippetsAreThereAfterReopening() throws {
        let saved = try store.add(ClipContent(text: "keep me"))
        let reopened = try SnippetStore(folder: folder.appending(path: "Store"))
        #expect(try reopened.snippets().map(\.id) == [saved.id])
        #expect(try reopened.content(of: saved.id).plainText == "keep me")
    }

    @Test func deletingRemovesTheFilesToo() throws {
        let snippet = try store.add(ClipContent(files: [makeFile("a.txt")]))
        #expect(try storedFiles().count == 1)
        try store.delete(snippet.id)
        #expect(try storedFiles().isEmpty)
        #expect(try store.snippets().isEmpty)
        #expect(throws: SnippetError.notFound) { try store.content(of: snippet.id) }
        #expect(throws: SnippetError.notFound) { try store.delete(snippet.id) }
    }

    @Test func aFailedAddLeavesNothingBehind() throws {
        let files = [try makeFile("real.txt"), folder.appending(path: "missing.txt")]
        #expect(throws: (any Error).self) { try store.add(ClipContent(files: files)) }
        #expect(try store.snippets().isEmpty)
        #expect(try storedFiles().isEmpty)
    }

    @Test func aMissingFileIsReported() throws {
        let snippet = try store.add(ClipContent(files: [makeFile("gone.txt")]))
        try FileManager.default.removeItem(at: folder.appending(path: "Store/Files/\(snippet.id.uuidString)"))
        #expect(throws: SnippetError.fileMissing("gone.txt")) { try store.content(of: snippet.id) }
    }

    @Test func anEmptyClipboardIsRefused() {
        pasteboard.clearContents()
        #expect(throws: SnippetError.nothingToAdd) { try ClipContent(pasteboard: pasteboard) }
        #expect(throws: SnippetError.nothingToAdd) { try ClipContent(text: "") }
    }

    @Test func promisedFilesAreRefusedOrStripped() throws {
        let delegate = DummyPromiseDelegate()
        let provider = NSFilePromiseProvider(fileType: UTType.png.identifier, delegate: delegate)
        pasteboard.clearContents()
        pasteboard.writeObjects([provider])
        #expect(throws: SnippetError.nothingToAdd) { try ClipContent(pasteboard: pasteboard) }

        put([[(.init("com.apple.NSFilePromiseItemMetaData"), Data([1, 2, 3])), (.string, Data("kept".utf8))]])
        let result = try roundTrip()
        #expect(result == [["public.utf8-plain-text": Data("kept".utf8)]])
    }

    @Test func symlinksAndFinderAliasesKeepTargetKindAndText() throws {
        let real = try makeFile("target.txt", Data("inside target".utf8))
        let symlink = folder.appending(path: "link_without_ext")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: real)
        let alias = folder.appending(path: "target_alias")
        let bookmark = try real.bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
        try URL.writeBookmarkData(bookmark, to: alias)

        for url in [symlink, alias] {
            let snippet = try store.add(ClipContent(files: [url]))
            #expect(snippet.kind == .text)
            #expect(snippet.text == "inside target")
            #expect(snippet.title == "target.txt")
            guard case .file(let out) = try store.content(of: snippet.id).items.first else {
                Issue.record("Expected file item")
                continue
            }
            #expect(try String(contentsOf: out, encoding: .utf8) == "inside target")
        }
    }

    @Test func nonUTF8TextFilesAreIndexed() throws {
        let utf16 = try #require("café notes".data(using: .utf16))
        let file = try makeFile("utf16.txt", utf16)
        let snippet = try store.add(ClipContent(files: [file]))
        #expect(snippet.kind == .text)
        #expect(snippet.text == "café notes")
        #expect(try store.snippets(SnippetQuery(search: "cafe")).map(\.id) == [snippet.id])
    }

    @Test func readOnlyDirectoriesDeleteCleanly() throws {
        let roDir = folder.appending(path: "readonly_dir")
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        try Data("locked".utf8).write(to: roDir.appending(path: "inner.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }

        let snippet = try store.add(ClipContent(files: [roDir]))
        #expect(try storedFiles().count == 1)
        try store.delete(snippet.id)
        #expect(try storedFiles().isEmpty)
    }

    @Test func batchAddAndPaginationWork() throws {
        let contents = try ["one", "two", "three"].map { try ClipContent(text: $0) }
        let saved = try store.add(contents)
        #expect(saved.count == 3)
        #expect(try store.snippets(SnippetQuery(limit: 1, offset: 0)).map(\.title) == ["three"])
        #expect(try store.snippets(SnippetQuery(limit: 1, offset: 1)).map(\.title) == ["two"])
        #expect(try store.snippets(SnippetQuery(limit: 2, offset: 1)).map(\.title) == ["two", "one"])
    }

    @Test func addingFromManyTasksAtOnceKeepsEverything() async throws {
        let store = store
        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in 0..<50 {
                group.addTask { try store.add(ClipContent(text: "\(number)")) }
            }
            try await group.waitForAll()
        }
        #expect(try store.snippets().count == 50)
    }
}
