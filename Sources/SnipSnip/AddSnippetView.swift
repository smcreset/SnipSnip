import SnipSnipCore
import SwiftUI

struct AddSnippetView: View {
    @Bindable var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var contents: [ClipContent] = []
    @State private var isFromClipboard = true
    @State private var prepared: PreparedFirstItem?
    @State private var name = ""
    @State private var folder: Folder.ID?
    @State private var isChoosingFiles = false
    @State private var isDropTarget = false
    @State private var isSaving = false

    private struct PreparedFirstItem: Sendable {
        let kind: SnippetKind
        let defaultTitle: String
        let previewText: String?
        let snippetPreview: SnippetPreview
        let cardPreview: CardPreview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Add snippet").font(.title2.bold())
            dropZone
            if !contents.isEmpty {
                section(isFromClipboard ? "From your clipboard" : "Ready to add") { summary }
            }
            if contents.count == 1 {
                section("Name") {
                    TextField("Name", text: $name, prompt: Text(prepared?.defaultTitle ?? "Snippet"))
                        .labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large)
                }
            }
            section("Folder") { FolderPicker(library: library, selection: $folder) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(library.folder(folder).map { "Add to \($0.name)" } ?? "Add") { save() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(.accentFill)
                    .disabled(contents.isEmpty || isSaving)
            }
            .controlSize(.large)
        }
        .padding(26)
        .frame(width: 540)
        .tint(.accent)
        .onAppear { folder = library.currentFolder }
        .task(id: library.addRequests) {
            // Yield so the sheet presents before querying lazy pasteboard data providers.
            await Task.yield()
            guard !Task.isCancelled else { return }
            if let clip = try? ClipContent(pasteboard: Surroundings.pasteboard) {
                contents = [clip]
                isFromClipboard = true
            } else if isFromClipboard {
                contents = []
            }
        }
        .task(id: contents) {
            prepared = nil
            if let first = contents.first {
                let result = await Self.prepare(first)
                if !Task.isCancelled { prepared = result }
            }
        }
        .fileImporter(isPresented: $isChoosingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { use(urls) }
        }
        .alert("Something went wrong", isPresented: Binding($library.problem), presenting: library.problem) { _ in
        } message: { Text($0) }
    }

    private var dropZone: some View {
        VStack(spacing: 7) {
            Image(systemName: "square.and.arrow.down").font(.title).foregroundStyle(.accent)
            Text("Drop files here").fontWeight(.semibold)
            Button("Choose Files…") { isChoosingFiles = true }.buttonStyle(.plain).foregroundStyle(.accent).underline()
        }
        .frame(maxWidth: .infinity, minHeight: 124)
        .background(isDropTarget ? AnyShapeStyle(Color.accent.opacity(0.14)) : AnyShapeStyle(.quinary), in: .rect(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(isDropTarget ? Color.accent : .secondary, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
        }
        .dropDestination(for: URL.self) { urls, _ in use(urls) } isTargeted: { isDropTarget = $0 }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            content()
        }
    }

    private var summary: some View {
        let title = prepared?.defaultTitle ?? "…"
        return HStack(spacing: 14) {
            PreviewArea(kind: prepared?.kind ?? .other, title: title,
                        text: prepared?.previewText, preview: prepared?.cardPreview)
                .frame(width: 190, height: 84).clipShape(.rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold).lineLimit(2)
                if contents.count > 1 {
                    Text("and \(contents.count - 1) more, saved separately").foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(.quinary, in: .rect(cornerRadius: 16))
    }

    @discardableResult
    private func use(_ urls: [URL]) -> Bool {
        let files = urls.filter(\.isFileURL).compactMap { try? ClipContent(files: [$0]) }
        guard !files.isEmpty else { return false }
        contents = files
        isFromClipboard = false
        name = ""
        return true
    }

    private func save() {
        isSaving = true
        let preparedPreview = (contents.count == 1 ? prepared : nil).map { ($0.snippetPreview, $0.cardPreview) }
        Task {
            if await library.add(
                contents, title: contents.count == 1 ? name : nil, folder: folder, preparedPreview: preparedPreview
            ) {
                dismiss()
            } else {
                isSaving = false
            }
        }
    }

    @concurrent private static func prepare(_ content: ClipContent) async -> PreparedFirstItem {
        let description = content.describe(maxTextLength: 200)
        let snippetPreview = (description.kind == .text || description.kind == .other)
            ? SnippetPreview() : SnippetPreview(of: content)
        return PreparedFirstItem(
            kind: description.kind,
            defaultTitle: description.title,
            previewText: description.plainText,
            snippetPreview: snippetPreview,
            cardPreview: CardPreview(snippetPreview))
    }
}
