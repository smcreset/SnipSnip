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
        try self.init(items: files.map { .file(Self.resolveFile($0)) })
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
            return .file(resolveFile(url))
        }
        let representations = item.types.compactMap { type -> Representation? in
            // Promised files don't exist until the source app writes them, so they can't be saved.
            guard !isFilePromise(type),
                  let data = item.data(forType: type) else { return nil }
            return Representation(type: type.rawValue, data: data)
        }
        // Some apps add empty marker formats; keep those, but not an item that has nothing else.
        return representations.contains { !$0.data.isEmpty } ? .data(representations) : nil
    }

    private static func isFilePromise(_ type: NSPasteboard.PasteboardType) -> Bool {
        let raw = type.rawValue
        return raw.hasPrefix("com.apple.pasteboard.promised")
            || raw == "com.apple.NSFilePromiseItemMetaData"
            || raw == "com.apple.pasteboard.NSFilePromiseID"
            || raw == "NSFilesPromisePboardType"
    }

    /// Resolves Finder file-reference URLs, Finder aliases, and symbolic links to their target path.
    package static func resolveFile(_ url: URL) -> URL {
        let standardized = ((url as NSURL).filePathURL ?? url).standardizedFileURL
        let values = try? standardized.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey])
        guard values?.isAliasFile == true || values?.isSymbolicLink == true else { return standardized }
        if let resolved = try? URL(resolvingAliasFileAt: standardized, options: [.withoutUI, .withoutMounting]) {
            return resolved.resolvingSymlinksInPath()
        }
        return standardized.resolvingSymlinksInPath()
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
        let parts = items.compactMap { $0.plainText(kind: $0.kind) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    public var defaultTitle: String {
        if let fileTitle = Self.fileTitle(for: items) { return fileTitle }
        return Self.defaultTitle(kind: kind, plainText: plainText, items: items)
    }

    /// Computes kind, default title, and truncated plain text in a single pass without redundant file reads or RTF parses.
    package func describe(maxTextLength: Int) -> (kind: SnippetKind, title: String, plainText: String?) {
        let itemKinds = items.map(\.kind)
        let uniqueKinds = Set(itemKinds)
        let kind: SnippetKind = uniqueKinds.count == 1 ? uniqueKinds.first! : .other
        let parts = zip(items, itemKinds).compactMap { item, itemKind in item.plainText(kind: itemKind) }
        let fullText = parts.isEmpty ? nil : parts.joined(separator: "\n")
        let title = Self.defaultTitle(kind: kind, plainText: fullText, items: items)
        let truncated = fullText.map { String($0.prefix(maxTextLength)) }
        return (kind, title, truncated)
    }

    private static func fileTitle(for items: [Item]) -> String? {
        let names = items.compactMap { if case .file(let url) = $0 { url.lastPathComponent } else { nil } }
        guard let first = names.first else { return nil }
        return names.count == 1 ? first : "\(first) and \(names.count - 1) more"
    }

    private static func defaultTitle(kind: SnippetKind, plainText: String?, items: [Item]) -> String {
        if let fileTitle = fileTitle(for: items) { return fileTitle }
        if let plainText, let firstLine = firstNonEmptyLine(in: plainText) { return firstLine }
        return switch kind {
        case .text: "Text"
        case .image: "Image"
        case .audio: "Audio"
        case .pdf: "PDF"
        case .other: "Snippet"
        }
    }

    /// Scans only until the first non-whitespace line instead of eagerly splitting the entire string.
    private static func firstNonEmptyLine(in text: String) -> String? {
        var start = text.startIndex
        while start < text.endIndex {
            let end = text[start...].firstIndex(where: \.isNewline) ?? text.endIndex
            let trimmed = text[start..<end].trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { return String(trimmed.prefix(80)) }
            start = end < text.endIndex ? text.index(after: end) : end
        }
        return nil
    }
}

extension ClipContent.Item {
    /// Files up to this size are read for their text; bigger ones are saved without it.
    private static let readableTextFileSize = 1_000_000

    var kind: SnippetKind {
        switch self {
        case .file(let url):
            let resolved = ClipContent.resolveFile(url)
            let contentType = (try? resolved.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            let usableType = (contentType == .symbolicLink || contentType == .aliasFile) ? nil : contentType
            let type = usableType ?? UTType(filenameExtension: resolved.pathExtension)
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

    var plainText: String? { plainText(kind: kind) }

    fileprivate func plainText(kind: SnippetKind) -> String? {
        switch self {
        case .file(let url):
            let resolved = ClipContent.resolveFile(url)
            guard kind == .text,
                  let size = (try? resolved.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                  size <= Self.readableTextFileSize else { return nil }
            if let utf8 = try? String(contentsOf: resolved, encoding: .utf8) { return utf8 }
            var encoding: String.Encoding = .utf8
            return try? String(contentsOf: resolved, usedEncoding: &encoding)
        case .data(let representations):
            func data(_ type: NSPasteboard.PasteboardType) -> Data? {
                representations.first { $0.type == type.rawValue }?.data
            }
            if let string = data(.string) { return String(data: string, encoding: .utf8) }
            if let utf16 = data(.init("public.utf16-external-plain-text")) ?? data(.init("public.utf16-plain-text")),
               let decoded = String(data: utf16, encoding: .utf16) {
                return decoded
            }
            guard kind == .text else { return nil }
            if let rtf = data(.rtf) { return NSAttributedString(rtf: rtf, documentAttributes: nil)?.string }
            if let rtfd = data(.rtfd) { return NSAttributedString(rtfd: rtfd, documentAttributes: nil)?.string }
            return nil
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
