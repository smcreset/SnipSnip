import Foundation

public enum FolderColor: String, Codable, Sendable, CaseIterable {
    case red, orange, yellow, green, teal, blue, purple, pink
}

public struct Folder: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var color: FolderColor
    public let count: Int
}
