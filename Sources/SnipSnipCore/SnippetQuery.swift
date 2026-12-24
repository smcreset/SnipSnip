import AppKit

/// Which snippets a list shows.
public struct SnippetQuery: Hashable, Sendable {
    public static let recentCount = 10

    /// Only the ten newest snippets. The filter and search then apply within those.
    public var recentsOnly: Bool
    public var folder: Folder.ID?
    public var kind: SnippetKind?
    public var search: String
    public var limit: Int?
    public var offset: Int

    public init(
        recentsOnly: Bool = false, folder: Folder.ID? = nil, kind: SnippetKind? = nil, search: String = "",
        limit: Int? = nil, offset: Int = 0
    ) {
        self.recentsOnly = recentsOnly
        self.folder = folder
        self.kind = kind
        self.search = search
        self.limit = limit
        self.offset = offset
    }
}

/// SNIP_FOLDER and SNIP_PASTEBOARD keep test runs away from real snippets and the real clipboard.
public enum Surroundings {
    public static var folder: URL {
        ProcessInfo.processInfo.environment["SNIP_FOLDER"].map { URL(filePath: $0) } ?? SnippetStore.defaultFolder
    }

    @MainActor public static var pasteboard: NSPasteboard {
        ProcessInfo.processInfo.environment["SNIP_PASTEBOARD"].map { NSPasteboard(name: .init($0)) } ?? .general
    }
}
