import SnipSnipCore
import SwiftUI
import UniformTypeIdentifiers

struct SnippetCard: View {
    let snippet: Snippet
    let library: Library
    @State private var preview: CardPreview?

    var body: some View {
        let currentPreview = preview ?? library.cachedPreview(of: snippet.id)
        VStack(spacing: 0) {
            PreviewArea(kind: snippet.kind, title: snippet.title, text: snippet.text, preview: currentPreview)
                .frame(height: 126)
            VStack(alignment: .leading, spacing: 4) {
                Text(snippet.title).font(.headline).lineLimit(1)
                    // Keep a file name's extension in view.
                    .truncationMode(snippet.text == nil ? .middle : .tail).help(snippet.title)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(snippet.details(pageCount: currentPreview?.pageCount, now: library.now))
                        // Always takes up its line, so cards in and out of folders line up.
                        HStack(spacing: 5) {
                            if let folder = library.folder(snippet.folderID) {
                                Circle().fill(folder.color.color).frame(width: 8, height: 8)
                                Text(folder.name)
                            } else {
                                Text(" ")
                            }
                        }
                    }
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 4)
                    CopyButton(snippet: snippet, library: library)
                }
            }
            .padding(EdgeInsets(top: 10, leading: 13, bottom: 10, trailing: 10))
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(.rect(cornerRadius: 16))
        .contentShape(.rect(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(.separator) }
        .shadow(color: .black.opacity(0.06), radius: 4, y: 2)
        .task(id: snippet.id) {
            guard snippet.kind != .text, snippet.kind != .other else { return }
            preview = await library.preview(of: snippet.id)
        }
    }
}

/// Used on cards and in the drawer.
struct CopyButton: View {
    let snippet: Snippet
    let library: Library
    var copied: () -> Void = {}

    private var isCopied: Bool { library.copiedID == snippet.id }

    var body: some View {
        Button { Task { if await library.copy(snippet) { copied() } } } label: {
            Label(isCopied ? "Copied" : "Copy", systemImage: isCopied ? "checkmark" : "doc.on.doc")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10).frame(height: 28)
                .foregroundStyle(isCopied ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(isCopied ? AnyShapeStyle(Color.accentFill) : AnyShapeStyle(.quaternary), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(isCopied ? "Copied \(snippet.title)" : "Copy \(snippet.title)")
    }
}

extension Snippet {
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        formatter.unitsStyle = .short
        return formatter
    }()

    /// For example "Image, 2 min. ago". Passing the time keeps the age current while a list is open.
    func details(pageCount: Int?, now: Date) -> String {
        let kind = switch kind {
        case .text: "Text"
        case .image: "Image"
        case .audio: "Audio"
        case .pdf: pageCount.map { $0 == 1 ? "1 page" : "\($0) pages" } ?? "PDF"
        case .other: byteCount.formatted(.byteCount(style: .file))
        }
        guard now.timeIntervalSince(createdAt) >= 60 else { return "\(kind), now" }
        return "\(kind), \(Self.relativeFormatter.localizedString(for: createdAt, relativeTo: now))"
    }
}

/// The picture at the top of a card, also used when adding a snippet.
struct PreviewArea: View {
    let kind: SnippetKind
    let title: String
    let text: String?
    let preview: CardPreview?

    var body: some View {
        Rectangle().fill(.quinary).overlay(alignment: kind == .pdf ? .top : .center) { content }
            .clipped()
            .contentShape(.rect)
            .accessibilityHidden(true)
    }

    @ViewBuilder private var content: some View {
        let trimmedText = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let image = preview?.image {
            if kind == .pdf {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
                    .frame(width: 112).shadow(color: .black.opacity(0.22), radius: 5, y: 2).padding(.top, 14)
            } else {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            }
        } else if let levels = preview?.levels, !levels.isEmpty {
            waveform(levels)
        } else if kind == .text, !trimmedText.isEmpty {
            HStack(alignment: .top, spacing: 11) {
                if let color = Color(hexCode: trimmedText) {
                    RoundedRectangle(cornerRadius: 9).fill(color).frame(width: 34, height: 34)
                }
                Text(trimmedText)
                    .font(.system(size: 13)).lineSpacing(2)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if kind == .other || kind == .text || preview != nil {
            VStack(spacing: 6) {
                Image(nsImage: Self.icon(kind: kind, title: title)).resizable().scaledToFit().frame(width: 64, height: 64)
                if kind == .audio, let duration = preview?.duration {
                    durationLabel(duration)
                }
            }
        }
    }

    private func waveform(_ levels: [Double]) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 2) {
                ForEach(levels.indices, id: \.self) { index in
                    Capsule().fill(.accent).frame(maxWidth: 3).frame(height: max(3, 44 * levels[index]))
                }
            }
            if let duration = preview?.duration {
                durationLabel(duration)
            }
        }
        .padding(.horizontal, 16)
    }

    private func durationLabel(_ duration: Double) -> some View {
        Text(Duration.seconds(duration), format: .time(pattern: duration < 3600 ? .minuteSecond : .hourMinuteSecond))
            .font(.callout).monospacedDigit()
    }

    static func icon(kind: SnippetKind, title: String) -> NSImage {
        let type = UTType(filenameExtension: (title as NSString).pathExtension)
        let fallback: UTType = switch kind {
        case .image: .image
        case .audio: .audio
        case .pdf: .pdf
        case .text, .other: .data
        }
        return NSWorkspace.shared.icon(for: type ?? fallback)
    }
}

extension Color {
    /// A color written as #RRGGBB and nothing else.
    init?(hexCode text: String) {
        let code = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard code.count == 7, code.first == "#", let value = UInt32(code.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(value >> 16) / 255, green: Double(value >> 8 & 255) / 255, blue: Double(value & 255) / 255)
    }
}
