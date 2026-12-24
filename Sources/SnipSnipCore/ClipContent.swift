import AppKit
import UniformTypeIdentifiers

/// Everything needed to put something on the clipboard exactly as it was copied:
/// each item, with every format its app offered, in the original order.
public struct ClipContent: Sendable, Equatable {
    public struct Representation: Sendable, Equatable {
        public let type: String
        public let data: Data

        public init(type: String, data: Data) {
            self.type = type
            self.data = data
        }
    }

    public enum Item: Sendable, Equatable {
        case data([Representation])
        case file(URL)
    }

    public let items: [Item]

    public init(items: [Item]) throws {
        guard !items.isEmpty else { throw SnippetError.nothingToAdd }
        self.items = items
    }

    public init(text: String) throws {
        guard !text.isEmpty else { throw SnippetError.nothingToAdd }
        try self.init(items: [.data([
            Representation(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(text.utf8)),
        ])])
    }

    public init(files: [URL]) throws {
        try self.init(items: files.map { .file($0.standardizedFileURL) })
    }

    /// macOS expects clipboard access on the main thread. Saving the result can happen elsewhere.
    @MainActor
    public init(pasteboard: NSPasteboard) throws {
        try self.init(items: (pasteboard.pasteboardItems ?? []).compactMap(Self.read))
    }

    @MainActor
    private static func read(_ item: NSPasteboardItem) -> Item? {
        // A copied file is only a reference on the clipboard. Its other formats describe the
        // original (its path, its icon), so the file alone is kept.
        if let string = item.string(forType: .fileURL), let url = URL(string: string), url.isFileURL {
            // Finder's "file reference" URLs stop working if the file moves; resolve them now.
            return .file(((url as NSURL).filePathURL ?? url).standardizedFileURL)
        }
        let representations = item.types.compactMap { type -> Representation? in
            // Promised files don't exist until the source app writes them, so they can't be saved.
            guard !type.rawValue.hasPrefix("com.apple.pasteboard.promised"),
                  let data = item.data(forType: type) else { return nil }
            return Representation(type: type.rawValue, data: data)
        }
        // Some apps add empty marker formats; keep those, but not an item that has nothing else.
        return representations.contains { !$0.data.isEmpty } ? .data(representations) : nil
    }

    /// Replaces the clipboard. Everything is prepared first, so a failure while preparing
    /// leaves the current clipboard as it was.
    @MainActor
    public func write(to pasteboard: NSPasteboard) throws {
        let prepared = try items.map { item -> NSPasteboardItem in
            let result = NSPasteboardItem()
            switch item {
            case .data(let representations):
                for representation in representations {
                    guard result.setData(representation.data, forType: .init(representation.type)) else {
                        throw SnippetError.copyFailed
                    }
                }
            case .file(let url):
                guard result.setString(url.absoluteString, forType: .fileURL) else {
                    throw SnippetError.copyFailed
                }
            }
            return result
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects(prepared) else { throw SnippetError.copyFailed }
    }
}

// MARK: - What it is

extension ClipContent {
    public var kind: SnippetKind {
        let kinds = Set(items.map(\.kind))
        return kinds.count == 1 ? kinds.first! : .other
    }

    public var plainText: String? {
        let parts = items.compactMap(\.plainText)
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    public var defaultTitle: String {
        let names = items.compactMap { if case .file(let url) = $0 { url.lastPathComponent } else { nil } }
        if let first = names.first {
            return names.count == 1 ? first : "\(first) and \(names.count - 1) more"
        }
        let firstLine = plainText?.split(whereSeparator: \.isNewline)
            .lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        if let firstLine { return String(firstLine.prefix(80)) }
        return switch kind {
        case .text: "Text"
        case .image: "Image"
        case .audio: "Audio"
        case .pdf: "PDF"
        case .other: "Snippet"
        }
    }
}

extension ClipContent.Item {
    /// Files up to this size are read for their text; bigger ones are saved without it.
    private static let readableTextFileSize = 1_000_000

    var kind: SnippetKind {
        switch self {
        case .file(let url):
            let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
                ?? UTType(filenameExtension: url.pathExtension)
            return type.map(SnippetKind.init) ?? .other
        case .data(let representations):
            // Text wins: spreadsheets and word processors add a picture of the text they copy.
            let kinds = Set(representations.compactMap { representation -> SnippetKind? in
                // The system's own sound format isn't registered as a kind of audio.
                if representation.type == NSPasteboard.PasteboardType.sound.rawValue { return .audio }
                return UTType(representation.type).map(SnippetKind.init)
            })
            if representations.contains(where: { $0.type == NSPasteboard.PasteboardType.string.rawValue }) {
                return .text
            }
            // Browsers add HTML to a copied image, so formatted text comes after the rest.
            return [.pdf, .image, .audio, .text].first(where: kinds.contains) ?? .other
        }
    }

    var plainText: String? {
        switch self {
        case .file(let url):
            guard kind == .text,
                  let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size <= Self.readableTextFileSize else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        case .data(let representations):
            func data(_ type: NSPasteboard.PasteboardType) -> Data? {
                representations.first { $0.type == type.rawValue }?.data
            }
            if let string = data(.string) { return String(data: string, encoding: .utf8) }
            guard kind == .text, let rtf = data(.rtf) else { return nil }
            return NSAttributedString(rtf: rtf, documentAttributes: nil)?.string
        }
    }
}

extension SnippetKind {
    init(_ type: UTType) {
        self = if type.conforms(to: .pdf) { .pdf }
            else if type.conforms(to: .image) { .image }
            else if type.conforms(to: .audio) { .audio }
            else if type.conforms(to: .text) { .text }
            else { .other }
    }
}
