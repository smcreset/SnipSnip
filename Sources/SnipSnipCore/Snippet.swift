import Foundation

/// The type filters in the library, plus `other` for files that fit none of them.
public enum SnippetKind: String, Codable, Sendable, CaseIterable {
    case text, image, audio, pdf, other
}

/// What a list needs to show a snippet. The content itself is loaded only when it is copied.
public struct Snippet: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let title: String
    public let kind: SnippetKind
    /// The beginning of the snippet's plain text, enough for a preview.
    public let text: String?
    public let byteCount: Int
    public let createdAt: Date
    public let folderID: Folder.ID?
}

public enum SnippetError: LocalizedError, Equatable {
    case nothingToAdd
    case notFound
    case folderNotFound
    case fileMissing(String)
    case copyFailed

    public var errorDescription: String? {
        switch self {
        case .nothingToAdd: "There's nothing on the clipboard that can be saved."
        case .notFound: "That snippet no longer exists."
        case .folderNotFound: "That folder no longer exists."
        case .fileMissing(let name): "The saved file “\(name)” is missing."
        case .copyFailed: "The snippet couldn't be copied to the clipboard."
        }
    }
}
