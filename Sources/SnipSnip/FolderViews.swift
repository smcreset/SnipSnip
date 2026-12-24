import SnipSnipCore
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Declared in Info.plist. Only used while dragging within SnipSnip.
    nonisolated static let snippet = UTType(exportedAs: "app.snipsnip.snippet")
}

nonisolated struct DraggedSnippet: Codable, Transferable {
    let id: Snippet.ID

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .snippet).visibility(.ownProcess)
    }
}

/// What a folder accepts: a snippet from the library, or a file from another app.
nonisolated enum FolderDrop: Transferable {
    case snippet(DraggedSnippet)
    case file(URL)

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation { FolderDrop.snippet($0) }
        ProxyRepresentation { FolderDrop.file($0) }
    }
}

extension FolderColor {
    var color: Color {
        switch self {
        case .red: Color(red: 0.85, green: 0.23, blue: 0.17)
        case .orange: Color(red: 0.94, green: 0.50, blue: 0.24)
        case .yellow: Color(red: 0.85, green: 0.64, blue: 0)
        case .green: Color(red: 0.12, green: 0.62, blue: 0.42)
        case .teal: Color(red: 0.09, green: 0.58, blue: 0.65)
        case .blue: Color(red: 0.18, green: 0.44, blue: 0.87)
        case .purple: Color(red: 0.54, green: 0.34, blue: 0.84)
        case .pink: Color(red: 0.83, green: 0.28, blue: 0.56)
        }
    }
}

struct FolderRow: View {
    let folder: Folder
    let library: Library
    @State private var isDropTarget = false

    var body: some View {
        Label {
            Text(folder.name).lineLimit(1)
        } icon: {
            Image(systemName: "folder.fill").foregroundStyle(isDropTarget ? .white : folder.color.color)
        }
        .badge(folder.count)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(.rect)
        .foregroundStyle(isDropTarget ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        .background {
            if isDropTarget {
                // Darkened so white text stays readable on the lighter colors.
                RoundedRectangle(cornerRadius: 8).fill(folder.color.color.mix(with: .black, by: 0.25))
                    .padding(.horizontal, -6).padding(.vertical, -5)
            }
        }
        .dropDestination(for: FolderDrop.self) { items, _ in
            Task { await library.drop(items, into: folder.id) }
            return !items.isEmpty
        } isTargeted: { isDropTarget = $0 }
    }
}

/// Creates a folder, or changes one that exists.
struct FolderEditor: View {
    @Bindable var library: Library
    let folder: Folder?
    var onCreate: (Folder) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var color: FolderColor
    @State private var isSaving = false

    init(library: Library, folder: Folder?, onCreate: @escaping (Folder) -> Void = { _ in }) {
        self.library = library
        self.folder = folder
        self.onCreate = onCreate
        _name = State(initialValue: folder?.name ?? "")
        // Start with a color no folder has yet, so new folders are easy to tell apart.
        let used = Set(library.folders.map(\.color))
        _color = State(initialValue: folder?.color ?? [.blue, .green, .yellow, .purple, .teal, .pink, .orange, .red].first { !used.contains($0) } ?? .blue)
    }

    private var isNameEmpty: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill").font(.system(size: 32)).foregroundStyle(color.color)
                Text(folder == nil ? "New folder" : "Edit folder").font(.title2.bold())
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Name").font(.headline)
                TextField("Name", text: $name, prompt: Text("Folder name"))
                    .labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Color").font(.headline)
                HStack {
                    ForEach(FolderColor.allCases, id: \.self) { option in
                        if option != FolderColor.allCases.first { Spacer(minLength: 0) }
                        swatch(option)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(folder == nil ? "Create" : "Save") { save() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(.accentFill)
                    .disabled(isNameEmpty || isSaving)
            }
            .controlSize(.large)
        }
        .padding(22)
        .frame(width: 350)
        .alert("Something went wrong", isPresented: Binding($library.problem), presenting: library.problem) { _ in
        } message: { Text($0) }
    }

    private func swatch(_ option: FolderColor) -> some View {
        Button { color = option } label: {
            Circle().fill(option.color).frame(width: 26, height: 26)
                .overlay {
                    if option == color { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) }
                }
                .padding(3)
                .overlay { if option == color { Circle().strokeBorder(option.color, lineWidth: 2) } }
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .help(option.rawValue.capitalized)
        .accessibilityLabel(option.rawValue.capitalized)
        .accessibilityAddTraits(option == color ? .isSelected : [])
    }

    private func save() {
        isSaving = true
        Task {
            if let folder {
                if await library.update(folder, name: name, color: color) {
                    dismiss()
                } else {
                    isSaving = false
                }
            } else if let new = await library.addFolder(name: name, color: color) {
                onCreate(new)
                dismiss()
            } else {
                isSaving = false
            }
        }
    }
}

/// Folder buttons for choosing where a new snippet goes. Clicking the chosen one again clears it.
struct FolderPicker: View {
    let library: Library
    @Binding var selection: Folder.ID?
    @State private var isAddingFolder = false

    var body: some View {
        ViewThatFits(in: .vertical) {
            chips
            ScrollView { chips.padding(2) }
        }
        .frame(maxHeight: 118, alignment: .top)
        .fixedSize(horizontal: false, vertical: library.folders.count < 8)
        .sheet(isPresented: $isAddingFolder) {
            FolderEditor(library: library, folder: nil) { selection = $0.id }
        }
    }

    private var chips: some View {
        WrappingRow(spacing: 8) {
            ForEach(library.folders) { folder in
                let isSelected = selection == folder.id
                Button { selection = isSelected ? nil : folder.id } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder.fill").foregroundStyle(folder.color.color)
                        Text(folder.name).lineLimit(1)
                    }
                    .padding(.horizontal, 12).frame(height: 32)
                    .background(.quinary, in: .capsule)
                    .overlay { if isSelected { Capsule().strokeBorder(.accent, lineWidth: 2) } }
                    .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            Button { isAddingFolder = true } label: {
                Label("New Folder", systemImage: "plus").fontWeight(.semibold).foregroundStyle(.accent)
                    .padding(.horizontal, 6).frame(height: 32).contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Lays views out in a row and starts a new line when they no longer fit.
struct WrappingRow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, arrange(subviews, width: bounds.width).frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: .init(frame.size))
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            var size = view.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width {
                x = 0
                y += lineHeight + spacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (frames, CGSize(width: widest, height: y + lineHeight))
    }
}
