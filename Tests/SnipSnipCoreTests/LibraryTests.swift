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
}
