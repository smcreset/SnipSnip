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
        let kind = content.kind
        guard kind != .text, kind != .other,
              let item = content.items.first(where: { $0.kind == kind }) else { return }
        switch kind {
        case .image: readImage(item)
        case .pdf: readPDF(item)
        case .audio: readAudio(item)
        case .text, .other: break
        }
    }

    private mutating func readImage(_ item: ClipContent.Item) {
        switch item {
        case .file(let url):
            let resolved = ClipContent.resolveFile(url)
            image = CGImageSourceCreateWithURL(resolved as CFURL, nil).flatMap(Self.thumbnail)
        case .data(let representations):
            for representation in representations where UTType(representation.type)?.conforms(to: .image) == true {
                if let thumb = CGImageSourceCreateWithData(representation.data as CFData, nil).flatMap(Self.thumbnail) {
                    image = thumb
                    break
                }
            }
        }
    }

    private static func thumbnail(of source: CGImageSource) -> Data? {
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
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

    private mutating func readPDF(_ item: ClipContent.Item) {
        switch item {
        case .file(let url):
            let resolved = ClipContent.resolveFile(url)
            if let document = CGPDFDocument(resolved as CFURL) { renderPDF(document) }
        case .data(let representations):
            for representation in representations where UTType(representation.type)?.conforms(to: .pdf) == true {
                if let provider = CGDataProvider(data: representation.data as CFData),
                   let document = CGPDFDocument(provider), document.numberOfPages > 0 {
                    renderPDF(document)
                    break
                }
            }
        }
    }

    private mutating func renderPDF(_ document: CGPDFDocument) {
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

    private mutating func readAudio(_ item: ClipContent.Item) {
        switch item {
        case .file(let url):
            try? readAudio(at: ClipContent.resolveFile(url))
        case .data(let representations):
            for representation in representations where Self.isAudio(representation.type) {
                let ext = UTType(representation.type)?.preferredFilenameExtension
                let name = ext.map { "\(UUID().uuidString).\($0)" } ?? UUID().uuidString
                let url = FileManager.default.temporaryDirectory.appending(path: name)
                defer { try? FileManager.default.removeItem(at: url) }
                do {
                    try representation.data.write(to: url)
                    try readAudio(at: url)
                    break
                } catch {
                    duration = nil
                    levels = []
                }
            }
        }
    }

    private static func isAudio(_ type: String) -> Bool {
        type == "com.apple.cocoa.pasteboard.sound" || UTType(type)?.conforms(to: .audio) == true
    }

    private mutating func readAudio(at url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.sampleRate > 0 else { return }
        duration = Double(file.length) / file.processingFormat.sampleRate
        // Sampling a short stretch per bar keeps an hour-long recording as quick as a short one.
        let stride = file.length / Int64(Self.levelCount)
        guard stride > 0 else { return }
        let frames = AVAudioFrameCount(min(stride, 4096))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else { return }
        let channelCount = Int(buffer.format.channelCount)
        let isInterleaved = buffer.format.isInterleaved
        let peaks = (0..<Self.levelCount).map { index -> Double in
            do {
                file.framePosition = Int64(index) * stride
                try file.read(into: buffer, frameCount: frames)
            } catch {
                return 0
            }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0, let channels = buffer.floatChannelData else { return 0 }
            var peak: Float = 0
            if isInterleaved {
                let samples = channels[0]
                for i in 0..<(frameLength * channelCount) {
                    let v = abs(samples[i])
                    if v > peak { peak = v }
                }
            } else {
                for channel in 0..<channelCount {
                    let samples = channels[channel]
                    for i in 0..<frameLength {
                        let v = abs(samples[i])
                        if v > peak { peak = v }
                    }
                }
            }
            return Double(peak)
        }
        let loudest = peaks.max() ?? 0
        levels = peaks.map { loudest > 0 ? $0 / loudest : 0 }
    }
}
