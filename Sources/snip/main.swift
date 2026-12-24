// A small command for trying the core before the app has a window.
import AppKit
import SnipSnipCore

let usage = """
snip paste [title]     Save what's on the clipboard
snip add <file>...     Save files as one snippet
snip text <text>       Save a line of text
snip list              Show saved snippets, newest first
snip copy <number>     Copy a snippet back to the clipboard
"""

@MainActor
func run() throws {
    let folder = Surroundings.folder
    let pasteboard = Surroundings.pasteboard
    let arguments = Array(CommandLine.arguments.dropFirst())
    let rest = Array(arguments.dropFirst())

    func save(_ content: ClipContent, title: String? = nil) throws {
        let snippet = try SnippetStore(folder: folder).add(content, title: title)
        print("Saved “\(snippet.title)” (\(snippet.kind.rawValue))")
    }

    switch arguments.first {
    case "paste":
        try save(ClipContent(pasteboard: pasteboard), title: rest.isEmpty ? nil : rest.joined(separator: " "))
    case "add" where !rest.isEmpty:
        try save(ClipContent(files: rest.map { URL(filePath: $0) }))
    case "text" where !rest.isEmpty:
        try save(ClipContent(text: rest.joined(separator: " ")))
    case "list":
        for (index, snippet) in try SnippetStore(folder: folder).snippets().enumerated() {
            let size = snippet.byteCount.formatted(.byteCount(style: .file))
            print("\(index + 1). \(snippet.title)  [\(snippet.kind.rawValue), \(size)]")
        }
    case "copy":
        let store = try SnippetStore(folder: folder)
        let snippets = try store.snippets()
        guard let number = rest.first.flatMap({ Int($0) }), snippets.indices.contains(number - 1) else {
            throw SnippetError.notFound
        }
        try store.content(of: snippets[number - 1].id).write(to: pasteboard)
        print("Copied “\(snippets[number - 1].title)”")
    default:
        print(usage)
    }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
