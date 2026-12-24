import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// A small picture or waveform, made once when a snippet is saved.
public struct SnippetPreview: Sendable, Equatable {
    public var image: Data?
    public var pageCount: Int?
    public var duration: Double?
    /// Loudness across the recording, from 0 to 1.
    public var levels: [Double] = []

    public init() {}

    static let longestSide = 640
    static let levelCount = 36

    /// Reads and decodes the content, so call it off the main thread.
    /// Content that can't be read gives an empty preview.
    public init(of content: ClipContent) {
        guard let item = content.items.first(where: { $0.kind == content.kind }) else { return }
        switch content.kind {
        case .image: image = item.data(for: .image).flatMap(Self.thumbnail)
        case .pdf: item.data(for: .pdf).map { readPDF($0) }
        case .audio: try? readAudio(item)
        case .text, .other: break
        }
    }

    private static func thumbnail(of data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: longestSide,
              ] as CFDictionary) else { return nil }
        return encode(image)
    }

    private static func encode(_ image: CGImage) -> Data? {
        let isOpaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let result = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            result, (isOpaque ? UTType.jpeg : .png).identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? result as Data : nil
    }

    private mutating func readPDF(_ data: Data) {
        guard let provider = CGDataProvider(data: data as CFData), let document = CGPDFDocument(provider) else { return }
        pageCount = document.numberOfPages
        guard let page = document.page(at: 1) else { return }
        var size = page.getBoxRect(.cropBox).size
        if page.rotationAngle % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        guard size.width > 0, size.height > 0 else { return }
        let scale = Double(Self.longestSide) / max(size.width, size.height)
        guard let context = CGContext(
            data: nil, width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.scaleBy(x: scale, y: scale)
        context.concatenate(page.getDrawingTransform(
            .cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        image = context.makeImage().flatMap(Self.encode)
    }

    private mutating func readAudio(_ item: ClipContent.Item) throws {
        var temporary: URL?
        defer { temporary.map { try? FileManager.default.removeItem(at: $0) } }
        let url: URL
        if case .file(let file) = item {
            url = file
        } else {
            guard let data = item.data(for: .audio) else { return }
            url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            temporary = url
            try data.write(to: url)
        }
        let file = try AVAudioFile(forReading: url)
        duration = Double(file.length) / file.processingFormat.sampleRate
        // Sampling a short stretch per bar keeps an hour-long recording as quick as a short one.
        let stride = file.length / Int64(Self.levelCount)
        guard stride > 0 else { return }
        let frames = AVAudioFrameCount(min(stride, 4096))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return }
        let peaks = try (0..<Self.levelCount).map { index -> Double in
            file.framePosition = Int64(index) * stride
            try file.read(into: buffer, frameCount: frames)
            guard let samples = buffer.floatChannelData?[0] else { return 0 }
            return Double((0..<Int(buffer.frameLength)).reduce(Float(0)) { max($0, abs(samples[$1])) })
        }
        let loudest = peaks.max() ?? 0
        levels = peaks.map { loudest > 0 ? $0 / loudest : 0 }
    }
}

extension ClipContent.Item {
    func data(for type: UTType) -> Data? {
        switch self {
        case .file(let url):
            try? Data(contentsOf: url, options: .mappedIfSafe)
        case .data(let representations):
            representations.first {
                UTType($0.type)?.conforms(to: type) == true || (type == .audio && $0.type == "com.apple.cocoa.pasteboard.sound")
            }?.data
        }
    }
}
