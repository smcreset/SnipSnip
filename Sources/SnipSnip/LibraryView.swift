import SnipSnipCore
import SwiftUI

struct LibraryView: View {
    @Bindable var library: Library
    @State private var snippetToDelete: Snippet?
    @State private var folderToDelete: Folder?
    @State private var isDropTarget = false

    var body: some View {
        NavigationSplitView {
            List(selection: Binding($library.section)) {
                Label("Library", systemImage: "square.grid.2x2")
                    .badge(library.total).tag(Library.Section.all).listItemTint(.accent)
                Label("Recents", systemImage: "clock")
                    .badge(min(library.total, SnippetQuery.recentCount)).tag(Library.Section.recents).listItemTint(.accent)
                Section("Folders") {
                    ForEach(library.folders) { folder in
                        FolderRow(folder: folder, library: library)
                            .tag(Library.Section.folder(folder.id))
                            .contextMenu {
                                Button("Edit Folder…", systemImage: "pencil") { library.folderEdit = .init(folder: folder) }
                                Divider()
                                Button("Delete Folder…", systemImage: "trash", role: .destructive) { folderToDelete = folder }
                            }
                    }
                    Button { library.requestNewFolder() } label: {
                        Label("New Folder", systemImage: "plus").foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .selectionDisabled()
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 216, max: 300)
            .safeAreaInset(edge: .top) {
                SearchField(text: $library.search, focusRequests: library.searchRequests).padding(.horizontal, 10)
            }
        } detail: {
            grid
                .navigationTitle(library.title)
                .navigationSubtitle("^[\(library.snippets.count) snippet](inflect: true)")
                .toolbar { toolbar }
        }
        .tint(.accent)
        .frame(minWidth: 760, minHeight: 440)
        .task(id: library.query) {
            if !library.search.isEmpty {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            await library.followSnippets()
        }
        .task { await library.followTotal() }
        .task { await library.followFolders() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            library.refresh()
        }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in
            let isVisible = NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) }
            library.refresh(updateClock: isVisible)
        }
        .sheet(isPresented: $library.isAdding) { AddSnippetView(library: library) }
        .sheet(item: $library.folderEdit) { FolderEditor(library: library, folder: $0.folder) }
        .confirmationDialog(
            "Delete the folder “\(folderToDelete?.name ?? "")”?", isPresented: Binding($folderToDelete), presenting: folderToDelete
        ) { folder in
            Button("Delete Folder", role: .destructive) { Task { await library.delete(folder) } }
        } message: { _ in
            Text("Its snippets will stay in your library.")
        }
        .confirmationDialog(
            "Delete “\(snippetToDelete?.title ?? "")”?", isPresented: Binding($snippetToDelete), presenting: snippetToDelete
        ) { snippet in
            Button("Delete", role: .destructive) { Task { await library.delete(snippet) } }
        } message: { _ in
            Text("You can't undo this.")
        }
        .alert("Something went wrong", isPresented: mainWindowProblemBinding, presenting: library.problem) { _ in
        } message: { Text($0) }
    }

    private var mainWindowProblemBinding: Binding<Bool> {
        Binding {
            library.problem != nil && !library.isAdding && library.folderEdit == nil
        } set: {
            if !$0 { library.problem = nil }
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 320), spacing: 16)], spacing: 16) {
                ForEach(library.snippets) { snippet in
                    SnippetCard(snippet: snippet, library: library)
                        .draggable(DraggedSnippet(id: snippet.id)) { dragImage(snippet) }
                        .contextMenu {
                            Button("Copy", systemImage: "doc.on.doc") { Task { await library.copy(snippet) } }
                            Menu("Move to Folder", systemImage: "folder") {
                                Picker("Folder", selection: Binding { snippet.folderID } set: { target in
                                    Task { await library.move([snippet.id], to: target) }
                                }) {
                                    Text("None").tag(Folder.ID?.none)
                                    ForEach(library.folders) { Text($0.name).tag(Folder.ID?.some($0.id)) }
                                }
                                .pickerStyle(.inline).labelsHidden()
                            }
                            Divider()
                            Button("Delete…", systemImage: "trash", role: .destructive) { snippetToDelete = snippet }
                        }
                }
            }
            .padding(20)
        }
        .overlay { if library.isLoaded, library.snippets.isEmpty { emptyMessage } }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 18).strokeBorder(.tint, lineWidth: 3).padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let contents = urls.filter(\.isFileURL).compactMap { try? ClipContent(files: [$0]) }
            Task { await library.add(contents, folder: library.currentFolder) }
            return !contents.isEmpty
        } isTargeted: { isDropTarget = $0 }
    }

    private func dragImage(_ snippet: Snippet) -> some View {
        Text(snippet.title).font(.headline).lineLimit(1).frame(maxWidth: 200)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10))
    }

    @ViewBuilder private var emptyMessage: some View {
        if library.total == 0 {
            ContentUnavailableView {
                Label("No snippets yet", systemImage: "scissors")
            } description: {
                Text("Drop files here, or add what's on your clipboard.")
            } actions: {
                Button("Add Snippet") { library.requestAddSnippet() }
            }
        } else if let folder = library.folder(library.currentFolder), folder.count == 0 {
            ContentUnavailableView("\(folder.name) is empty", systemImage: "folder",
                                   description: Text("Drag snippets here from your library, or drop files."))
        } else {
            ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                   description: Text("Try another filter or search."))
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            KindPicker(kind: $library.kind)
        }
        ToolbarItem(placement: .primaryAction) {
            Button { library.requestAddSnippet() } label: {
                Label("Add Snippet", systemImage: "plus").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.glassProminent)
            .tint(.accentFill)
            .help("Add a snippet (⌘N)")
        }
    }
}

struct KindPicker: View {
    @Binding var kind: SnippetKind?

    var body: some View {
        Picker("Type", selection: $kind) {
            Text("All").tag(SnippetKind?.none)
            Text("Images").tag(SnippetKind?.some(.image))
            Text("Audio").tag(SnippetKind?.some(.audio))
            Text("PDF").tag(SnippetKind?.some(.pdf))
            Text("Text").tag(SnippetKind?.some(.text))
        }
        .pickerStyle(.segmented)
    }
}

/// Used instead of `.searchable`, whose clear button can empty the field without updating its text.
struct SearchField: View {
    @Binding var text: String
    /// Going up moves the cursor here.
    let focusRequests: Int
    /// Escape clears the field first, then does this.
    var onExitWhenEmpty: () -> Void = {}
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField("Search", text: $text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .onExitCommand { if text.isEmpty { onExitWhenEmpty() } else { text = "" } }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 28, height: 28).contentShape(.rect)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).padding(.trailing, -8)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(.quaternary, in: .capsule)
        .overlay { if isFocused { Capsule().strokeBorder(.accent, lineWidth: 2) } }
        .contentShape(.capsule)
        .onTapGesture { isFocused = true }
        .onChange(of: focusRequests) { isFocused = true }
    }
}

extension Color {
    /// The orange of classic scissor handles: deep enough to read on white, lighter in dark mode.
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.604, blue: 0.361, alpha: 1)
            : NSColor(srgbRed: 0.761, green: 0.282, blue: 0.039, alpha: 1)
    })
    /// Behind white text in both modes.
    static let accentFill = Color(red: 0.761, green: 0.282, blue: 0.039)
}

extension ShapeStyle where Self == Color {
    static var accent: Color { Color.accent }
    static var accentFill: Color { Color.accentFill }
}

extension Binding where Value == Bool {
    /// True while there is a value; setting it to false clears the value.
    init<Wrapped>(_ optional: Binding<Wrapped?>) {
        self.init { optional.wrappedValue != nil } set: { if !$0 { optional.wrappedValue = nil } }
    }
}

extension Binding where Value == Library.Section? {
    /// A sidebar can be deselected by clicking empty space; keep the current section instead.
    init(_ section: Binding<Library.Section>) {
        self.init { section.wrappedValue } set: { if let new = $0 { section.wrappedValue = new } }
    }
}
