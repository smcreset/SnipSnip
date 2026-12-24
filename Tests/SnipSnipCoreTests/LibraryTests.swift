import AppKit
import AVFoundation
import GRDB
import Testing
@testable import SnipSnipCore

final class LibraryTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "SnipSnipTests-\(UUID().uuidString)")
    let store: SnippetStore

    init() throws { store = try SnippetStore(folder: folder.appending(path: "Store")) }

    deinit { try? FileManager.default.removeItem(at: folder) }

    @discardableResult
    func add(_ text: String, title: String? = nil) throws -> Snippet { try store.add(ClipContent(text: text), title: title) }

    func search(_ text: String, kind: SnippetKind? = nil) throws -> [String] {
        try store.snippets(SnippetQuery(kind: kind, search: text)).map(\.title)
    }

    func makeImage(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:]))
    }

    func size(of data: Data?) -> CGSize? {
        data.flatMap(NSBitmapImageRep.init).map { CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) }
    }

    // MARK: Search and filters

    @Test func searchLooksInTitlesAndText() throws {
        try add("git reset --soft HEAD~1", title: "Undo last commit")
        try add("Queria um café, por favor", title: "Coffee")
        #expect(try search("undo") == ["Undo last commit"])
        #expect(try search("RESET") == ["Undo last commit"])
        #expect(try search("com la") == ["Undo last commit"]) // beginnings of words, in any order
        #expect(try search("cafe") == ["Coffee"]) // accents don't matter
        #expect(try search("tea").isEmpty)
        #expect(try search("  ").count == 2)
    }

    @Test(arguments: ["\"", "*", "a\" OR b", "NEAR(", "title:x", "%", "'; DROP TABLE snippet; --", "~", "(", "-"])
    func oddSearchesAreSafe(text: String) throws {
        try add("plain")
        #expect(try search(text).isEmpty)
        #expect(try store.snippets().count == 1)
    }

    @Test func symbolsCanBeFound() throws {
        try add("100 %", title: "Percent")
        try add("plain")
        #expect(try search("%") == ["Percent"])
    }

    @Test func mixedWordsAndSymbolsRequireBoth() throws {
        try add("Learn C++ today", title: "CPP")
        try add("Learn C today", title: "Plain C")
        try add("echo $PATH", title: "Path Var")
        try add("garden path", title: "Walk")
        #expect(try search("C++") == ["CPP"])
        #expect(try search("c++") == ["CPP"])
        #expect(try search("$path") == ["Path Var"])
    }

    @Test func filtersCombineWithSearchAndRecents() throws {
        let image = try ClipContent(items: [.data([.init(type: "public.png", data: makeImage(width: 4, height: 4))])])
        try store.add(image, title: "red old")
        for number in 1...10 { try add("red \(number)") }
        try store.add(image, title: "red new")
        #expect(try search("red", kind: .image) == ["red new", "red old"])
        #expect(try store.snippets(SnippetQuery(recentsOnly: true, kind: .image)).map(\.title) == ["red new"])
        #expect(try store.snippets(SnippetQuery(recentsOnly: true)).count == 10)
    }

    @Test func deletedSnippetsLeaveSearch() throws {
        try store.delete(add("goodbye").id)
        #expect(try search("goodbye").isEmpty)
    }

    @Test func listsLoadOnlyTheBeginningOfLongText() throws {
        try add(String(repeating: "word ", count: 5_000) + "needle", title: "Long")
        #expect(try store.snippets().first?.text?.count == 400)
        #expect(try search("needle") == ["Long"])
    }

    @Test func listsUpdateWhenSnippetsChange() async throws {
        var updates = store.updates(SnippetQuery()).makeAsyncIterator()
        #expect(try await updates.next()?.count == 0)
        let snippet = try add("new")
        #expect(try await updates.next()?.map(\.id) == [snippet.id])
        try store.delete(snippet.id)
        #expect(try await updates.next()?.count == 0)
    }

    // MARK: Previews

    @Test func imagesGetASmallPreviewInProportion() throws {
        let content = try ClipContent(items: [.data([.init(type: "public.png", data: makeImage(width: 3000, height: 1500))])])
        let preview = try store.preview(of: store.add(content).id)
        #expect(size(of: preview.image) == CGSize(width: 640, height: 320))
    }

    @Test func imagePreviewFallsBackPastUndecodableRepresentation() throws {
        let svg = Data("<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)
        let png = try makeImage(width: 40, height: 20)
        let content = try ClipContent(items: [.data([
            .init(type: "public.svg-image", data: svg),
            .init(type: "public.png", data: png),
        ])])
        let preview = try store.preview(of: store.add(content).id)
        #expect(size(of: preview.image) == CGSize(width: 40, height: 20))
    }

    @Test func pdfsShowTheirFirstPage() throws {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 400)
        let context = try #require(CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil))
        for _ in 0..<3 {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 0, y: 0, width: 200, height: 200)) // black bottom half
            context.endPDFPage()
        }
        context.closePDF()
        let content = try ClipContent(items: [.data([.init(type: "com.adobe.pdf", data: data as Data)])])
        let preview = try store.preview(of: store.add(content).id)
        #expect(preview.pageCount == 3)
        #expect(size(of: preview.image) == CGSize(width: 320, height: 640))
        let bitmap = try #require(preview.image.flatMap(NSBitmapImageRep.init))
        #expect(try #require(bitmap.colorAt(x: 160, y: 100)).brightnessComponent > 0.95)
        #expect(try #require(bitmap.colorAt(x: 160, y: 600)).brightnessComponent < 0.05)
    }

    @Test func audioShowsItsLengthAndLoudness() throws {
        let url = folder.appending(path: "tone.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        for index in 0..<16000 { buffer.floatChannelData![0][index] = index < 8000 ? 0 : sin(Float(index) * 0.3) * 0.5 }
        do { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }

        for content in [try ClipContent(files: [url]),
                        try ClipContent(items: [.data([.init(type: "com.microsoft.waveform-audio", data: Data(contentsOf: url))])])] {
            let preview = try store.preview(of: store.add(content).id)
            #expect(preview.duration == 2)
            #expect(preview.levels.count == 36)
            #expect(preview.levels.first == 0)
            #expect(try #require(preview.levels.last) > 0.95)
        }
    }

    @Test func stereoRightChannelAudioIsSampled() throws {
        let url = folder.appending(path: "stereo.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000))
        buffer.frameLength = 16000
        for index in 0..<16000 {
            buffer.floatChannelData![0][index] = 0 // silent left channel
            buffer.floatChannelData![1][index] = index < 8000 ? 0 : sin(Float(index) * 0.3) * 0.5
        }
        do { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }

        let preview = try store.preview(of: store.add(ClipContent(files: [url])).id)
        #expect(preview.levels.count == 36)
        #expect(preview.levels.first == 0)
        #expect(try #require(preview.levels.last) > 0.95)
    }

    @Test func outsideChangesAreDetectedAcrossConnections() async throws {
        var updates = store.updates(SnippetQuery()).makeAsyncIterator()
        #expect(try await updates.next()?.isEmpty == true)
        // An idle check when nothing changed externally succeeds without errors.
        try store.checkForOutsideChanges()
        let outside = try SnippetStore(folder: folder.appending(path: "Store"))
        let added = try outside.add(ClipContent(text: "from cli"))
        try store.checkForOutsideChanges()
        #expect(try await updates.next()?.map(\.id) == [added.id])
    }

    @Test func unreadableFilesAreStillSaved() throws {
        for name in ["bad.png", "bad.pdf", "bad.m4a", "empty.wav"] {
            let url = folder.appending(path: name)
            try Data((name.hasPrefix("empty") ? "" : "not really").utf8).write(to: url)
            let snippet = try store.add(ClipContent(files: [url]))
            #expect(try store.preview(of: snippet.id).image == nil, "\(name)")
        }
        #expect(try store.snippets().count == 4)
    }

    @Test func snippetsFromBeforeSearchAndPreviewsStillWork() throws {
        let content = try ClipContent(items: [.data([.init(type: "public.png", data: makeImage(width: 8, height: 8))])])
        let id = try store.add(content, title: "Older").id
        // Put the database back the way step 1 left it, then open it again.
        let database = try DatabaseQueue(path: folder.appending(path: "Store/Snippets.sqlite").path)
        try database.write { db in
            try db.dropFTS5SynchronizationTriggers(forTable: "snippetSearch")
            try db.execute(sql: "DROP TABLE snippetSearch; DROP TABLE preview; DELETE FROM grdb_migrations WHERE identifier = 'v2'")
        }
        let reopened = try SnippetStore(folder: folder.appending(path: "Store"))
        #expect(try reopened.snippets(SnippetQuery(search: "older")).map(\.id) == [id])
        #expect(try size(of: reopened.preview(of: id).image) == CGSize(width: 8, height: 8))
    }

    @Test func upgradingFromV3KeepsContentPreviewsAndFolders() throws {
        // A library as 0.4.1 left it: one text snippet in a folder, and one saved image file.
        let library = folder.appending(path: "Upgraded")
        let (textID, imageID, folderID) = (UUID(), UUID(), UUID())
        let longText = "hello " + String(repeating: "x", count: 1000)
        let imageFolder = library.appending(path: "Files/\(imageID.uuidString)/0")
        let image = try makeImage(width: 8, height: 8)
        try FileManager.default.createDirectory(at: imageFolder, withIntermediateDirectories: true)
        try image.write(to: imageFolder.appending(path: "red.png"))
        let path = library.appending(path: "Snippets.sqlite").path
        let old = try DatabaseQueue(path: path)
        try SnippetStore.migrator.migrate(old, upTo: "v3")
        try old.write { db in
            try db.execute(
                sql: "INSERT INTO folder (id, name, color, createdAt) VALUES (?, 'Work', 'blue', 0)", arguments: [folderID.uuidString])
            let insert = "INSERT INTO snippet (id, title, kind, text, byteCount, createdAt, folderId) VALUES (?, ?, ?, ?, ?, ?, ?)"
            try db.execute(sql: insert, arguments: [textID.uuidString, "Greeting", "text", longText, 1006, 1, folderID.uuidString])
            try db.execute(sql: insert, arguments: [imageID.uuidString, "red.png", "image", nil, image.count, 2, nil])
            try db.execute(
                sql: "INSERT INTO representation (snippetId, itemIndex, type, data) VALUES (?, 0, 'public.utf8-plain-text', ?)",
                arguments: [textID.uuidString, Data(longText.utf8)])
            try db.execute(
                sql: "INSERT INTO representation (snippetId, itemIndex, path) VALUES (?, 0, '0/red.png')", arguments: [imageID.uuidString])
            // A page count no image would get, to tell the saved preview from one made again.
            try db.execute(
                sql: "INSERT INTO preview (snippetId, image, pageCount) VALUES (?, ?, 7)", arguments: [imageID.uuidString, image])
        }
        try old.close()

        let upgraded = try SnippetStore(folder: library)
        #expect(try upgraded.snippets().map(\.id) == [imageID, textID])
        #expect(try upgraded.snippets(SnippetQuery(folder: folderID)).map(\.id) == [textID])
        #expect(try upgraded.snippets(SnippetQuery(search: "hello")).map(\.text) == [String(longText.prefix(400))])
        #expect(try upgraded.preview(of: imageID).pageCount == 7)
        #expect(try upgraded.content(of: textID).items
            == [.data([.init(type: "public.utf8-plain-text", data: Data(longText.utf8))])])
        guard case .file(let file) = try upgraded.content(of: imageID).items.first else {
            Issue.record("Expected the saved file")
            return
        }
        #expect(try Data(contentsOf: file) == image)

        // The other tables must still belong to the replaced one, so deleting cleans them up.
        try upgraded.delete(imageID)
        let check = try DatabaseQueue(path: path)
        try check.read { db in
            try db.checkForeignKeys()
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM representation") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM preview") == 0)
        }
    }
}
