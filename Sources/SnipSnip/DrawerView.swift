import SnipSnipCore
import SwiftUI

struct DrawerView: View {
    @Bindable var library: Library
    let openLibrary: () -> Void
    let addSnippet: () -> Void
    let copied: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            rail
            Divider()
            VStack(spacing: 0) {
                header.padding(EdgeInsets(top: 14, leading: 14, bottom: 8, trailing: 14))
                list
                Divider()
                footer
            }
        }
        // Lightens the see-through background so text stays easy to read over any window.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.7))
        .tint(.accent)
        .task(id: library.isActive ? library.query : nil) {
            guard library.isActive else { return }
            if !library.search.isEmpty {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            await library.followSnippets()
        }
        .task(id: library.isActive) {
            guard library.isActive else { return }
            async let total: () = library.followTotal()
            async let folders: () = library.followFolders()
            _ = await (total, folders)
        }
    }

    private var rail: some View {
        ScrollView {
            VStack(spacing: 4) {
                railButton(.all, "Library") { Image(systemName: "square.grid.2x2") }
                railButton(.recents, "Recents") { Image(systemName: "clock") }
                if !library.folders.isEmpty {
                    Divider().frame(width: 22).padding(.vertical, 8)
                    ForEach(library.folders) { folder in
                        railButton(.folder(folder.id), folder.name) {
                            Image(systemName: "folder.fill").foregroundStyle(folder.color.color)
                        }
                    }
                }
            }
            .padding(.vertical, 14)
        }
        .scrollIndicators(.never)
        .frame(width: 56)
    }

    private func railButton(_ section: Library.Section, _ name: String, icon: () -> some View) -> some View {
        let isSelected = library.section == section
        return Button { library.section = section } label: {
            icon().font(.system(size: 16)).frame(width: 38, height: 38)
                .foregroundStyle(isSelected ? AnyShapeStyle(.accent) : AnyShapeStyle(.primary))
                .background(isSelected ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 12))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var header: some View {
        VStack(spacing: 11) {
            HStack {
                Text(library.title).font(.title2.bold()).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: addSnippet) {
                    Image(systemName: "plus").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 32, height: 32).background(.accentFill, in: .circle)
                }
                .buttonStyle(.plain).help("Add a snippet").accessibilityLabel("Add snippet")
            }
            SearchField(text: $library.search, focusRequests: library.searchRequests, onExitWhenEmpty: close)
            KindPicker(kind: $library.kind).labelsHidden().buttonSizing(.flexible)
        }
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("drawer-top")
                    ForEach(library.snippets) { DrawerRow(snippet: $0, library: library, copied: copied) }
                }
                .padding(.horizontal, 8)
            }
            .onChange(of: library.section) { proxy.scrollTo("drawer-top", anchor: .top) }
            .onChange(of: library.kind) { proxy.scrollTo("drawer-top", anchor: .top) }
            .onChange(of: library.snippets.first?.id) { proxy.scrollTo("drawer-top", anchor: .top) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if library.isLoaded, library.snippets.isEmpty {
                ContentUnavailableView(
                    library.total == 0 ? "No snippets yet" : "Nothing here",
                    systemImage: library.total == 0 ? "scissors" : "magnifyingglass",
                    description: Text(library.total == 0 ? "Choose + to add your first one." : "Try another folder, filter or search."))
            }
        }
    }

    private var footer: some View {
        HStack {
            Button(action: openLibrary) {
                Label("Open SnipSnip", systemImage: "macwindow").fontWeight(.semibold)
                    .frame(height: 32).contentShape(.rect)
            }
            .buttonStyle(.plain)
            Spacer()
            if let problem = library.problem {
                HStack(spacing: 4) {
                    Text(problem).font(.subheadline).foregroundStyle(.red).lineLimit(2).help(problem)
                    Button { library.problem = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss error")
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }
}

private struct DrawerRow: View {
    let snippet: Snippet
    let library: Library
    let copied: () -> Void
    @State private var preview: CardPreview?

    var body: some View {
        let currentPreview = preview ?? library.cachedPreview(of: snippet.id)
        HStack(spacing: 12) {
            SnippetThumbnail(snippet: snippet, preview: currentPreview)
            VStack(alignment: .leading, spacing: 3) {
                Text(snippet.title).font(.headline).lineLimit(1)
                    .truncationMode(snippet.text == nil ? .middle : .tail).help(snippet.title)
                HStack(spacing: 6) {
                    if let folder = library.folder(snippet.folderID) {
                        Circle().fill(folder.color.color).frame(width: 8, height: 8).help(folder.name)
                            .accessibilityLabel("In \(folder.name)")
                    }
                    Text(snippet.details(pageCount: currentPreview?.pageCount, now: library.now)).lineLimit(1)
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            CopyButton(snippet: snippet, library: library, copied: copied)
        }
        .padding(8)
        .background {
            if library.copiedID == snippet.id { RoundedRectangle(cornerRadius: 14).fill(.accent.opacity(0.12)) }
        }
        .task(id: snippet.id) {
            guard snippet.kind != .text, snippet.kind != .other else { return }
            preview = await library.preview(of: snippet.id)
        }
    }
}

private struct SnippetThumbnail: View {
    let snippet: Snippet
    let preview: CardPreview?

    var body: some View {
        Rectangle().fill(.quinary).overlay(alignment: snippet.kind == .pdf ? .top : .center) { content }
            .frame(width: 76, height: 52)
            .clipShape(.rect(cornerRadius: 9))
            .contentShape(.rect(cornerRadius: 9))
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(.separator) }
            .accessibilityHidden(true)
    }

    @ViewBuilder private var content: some View {
        let trimmedText = snippet.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let image = preview?.image {
            if snippet.kind == .pdf {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 38)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1).padding(.top, 7)
            } else {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            }
        } else if let levels = preview?.levels, !levels.isEmpty {
            HStack(spacing: 2) {
                ForEach(Array(stride(from: 0, to: levels.count, by: 3)), id: \.self) { index in
                    Capsule().fill(.accent).frame(width: 3, height: max(3, 30 * levels[index]))
                }
            }
        } else if snippet.kind == .text, let color = Color(hexCode: trimmedText) {
            RoundedRectangle(cornerRadius: 8).fill(color).frame(width: 32, height: 32)
        } else if snippet.kind == .text, !trimmedText.isEmpty {
            Text(trimmedText).font(.system(size: 9.5)).lineLimit(3)
                .padding(.horizontal, 7).padding(.vertical, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if snippet.kind == .other || snippet.kind == .text || preview != nil {
            Image(nsImage: PreviewArea.icon(kind: snippet.kind, title: snippet.title)).resizable().scaledToFit().frame(width: 34)
        }
    }
}
