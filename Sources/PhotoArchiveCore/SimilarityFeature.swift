import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Vision

/// What decides which of several copies of one video is worth keeping, besides its size.
public struct VideoTraits: Codable, Sendable, Equatable {
    public let hasAudio: Bool
    public let isHDR: Bool
    public let frameRate: Double
    public let hasCameraDetails: Bool
}

/// What one photo, or a few evenly spaced frames of one video, looks like.
struct SimilarityFeature: Codable, Sendable {
    /// Raise when stored values stop being comparable with newly computed ones.
    static let version = 2

    struct Frame: Codable, Sendable {
        /// Tiny RGB rendition: tells a resized copy from a merely alike picture.
        let colors: Data
        /// Unit-length Vision feature print as Int16: tells what is in the picture.
        let print: Data
    }

    let pixelWidth: Int
    let pixelHeight: Int
    let duration: Double?
    let frames: [Frame]
    var timeline: VideoTimeline?
    var traits: VideoTraits?

    static let gridSize = 16
    private static let analysisPixelSize = 512
    private static let printInputSize = 224
    private static let videoFramePositions = [0.1, 0.3, 0.5, 0.7, 0.9]

    static func make(for url: URL, kind: MediaKind) async -> SimilarityFeature? {
        switch kind {
        case .image: return autoreleasepool { image(url) }
        case .video: return await video(url)
        case .sidecar: return nil
        }
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    static func decode(_ data: Data) -> SimilarityFeature? {
        try? PropertyListDecoder().decode(SimilarityFeature.self, from: data)
    }

    // MARK: - Reading media

    private static func image(_ url: URL) -> SimilarityFeature? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let isRaw = (CGImageSourceGetType(source) as String?)?.contains("raw") ?? false
        // Small embedded JPEG thumbnails are too coarse to compare; RAW previews are not,
        // and using them avoids developing every RAW file.
        let create = isRaw
            ? kCGImageSourceCreateThumbnailFromImageIfAbsent
            : kCGImageSourceCreateThumbnailFromImageAlways
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, index, [
            create: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: analysisPixelSize
        ] as CFDictionary), let frame = frame(image) else { return nil }

        let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? image.width
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? image.height
        let isRotated = (width > height) != (image.width > image.height) && image.width != image.height
        return SimilarityFeature(
            pixelWidth: isRotated ? height : width,
            pixelHeight: isRotated ? width : height,
            duration: nil,
            frames: [frame]
        )
    }

    private static func video(_ url: URL) async -> SimilarityFeature? {
        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration).seconds,
           duration.isFinite, duration > 0,
           let track = try? await asset.loadTracks(withMediaType: .video).first,
           let geometry = try? await track.load(
               .naturalSize, .preferredTransform, .nominalFrameRate, .mediaCharacteristics
           ) {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: analysisPixelSize, height: analysisPixelSize)
            // Exact frames: a nearby key frame would differ between two encodings of one video.
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            var frames: [Frame] = []
            for position in videoFramePositions {
                let time = CMTime(seconds: duration * position, preferredTimescale: 600)
                guard let image = try? await generator.image(at: time).image,
                      let frame = autoreleasepool(invoking: { frame(image) })
                else { break }
                frames.append(frame)
            }
            if frames.count == videoFramePositions.count,
               let timeline = await VideoTimeline.make(asset: asset, duration: duration) {
                let size = geometry.0.applying(geometry.1)
                return SimilarityFeature(
                    pixelWidth: Int(abs(size.width)),
                    pixelHeight: Int(abs(size.height)),
                    duration: duration,
                    frames: frames,
                    timeline: timeline,
                    traits: VideoTraits(
                        hasAudio: (try? await asset.loadTracks(withMediaType: .audio).isEmpty) == false,
                        isHDR: geometry.3.contains(.containsHDRVideo),
                        frameRate: Double(geometry.2),
                        hasCameraDetails: await hasCameraDetails(asset)
                    )
                )
            }
        }

        guard let geometry = ExternalVideoTool.geometry(of: url), geometry.duration > 0,
              let timeline = ExternalVideoTool.timeline(of: url, geometry: geometry)
        else { return nil }
        var frames: [Frame] = []
        for position in videoFramePositions {
            guard let image = ExternalVideoTool.frame(
                of: url, at: geometry.duration * position, geometry: geometry, maxPixelSize: analysisPixelSize
            ), let frame = autoreleasepool(invoking: { frame(image) }) else { return nil }
            frames.append(frame)
        }
        return SimilarityFeature(
            pixelWidth: geometry.width, pixelHeight: geometry.height, duration: geometry.duration, frames: frames,
            timeline: timeline, traits: geometry.traits
        )
    }

    private static func hasCameraDetails(_ asset: AVAsset) async -> Bool {
        let makes: Set<AVMetadataIdentifier> = [
            .quickTimeMetadataMake, .quickTimeUserDataMake, .commonIdentifierMake
        ]
        let metadata = (try? await asset.load(.metadata)) ?? []
        return metadata.contains { $0.identifier.map(makes.contains) ?? false }
    }

    private static func frame(_ image: CGImage) -> Frame? {
        guard let colors = colors(image), let print = featurePrint(image) else { return nil }
        return Frame(colors: colors, print: print)
    }

    private static func colors(_ image: CGImage) -> Data? {
        guard let context = squareContext(image, size: gridSize), let bytes = context.data else { return nil }
        let pixels = UnsafeRawBufferPointer(start: bytes, count: context.bytesPerRow * gridSize)
        var output = Data(capacity: gridSize * gridSize * 3)
        for row in 0..<gridSize {
            for column in 0..<gridSize {
                let offset = row * context.bytesPerRow + column * 4
                output.append(contentsOf: pixels[offset..<offset + 3])
            }
        }
        return output
    }

    static func squareContext(
        _ image: CGImage, size: Int, quality: CGInterpolationQuality = .high
    ) -> CGContext? {
        guard let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.interpolationQuality = quality
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return context
    }

    private static func featurePrint(_ original: CGImage) -> Data? {
        // The print shifts with resolution, so every image is described at one size.
        guard let image = squareContext(original, size: printInputSize)?.makeImage() else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = VNGenerateImageFeaturePrintRequestRevision2
        guard (try? VNImageRequestHandler(cgImage: image).perform([request])) != nil,
              let observation = request.results?.first,
              observation.elementType == .float
        else { return nil }
        let values = observation.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let length = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard length > 0, length.isFinite else { return nil }
        return values.map { Int16(($0 / length * Float(Int16.max)).rounded()) }
            .withUnsafeBytes { Data($0) }
    }
}

extension SimilarityFeature.Frame {
    static let sameColorCorrelation = 0.985

    var unitPrint: [Float] {
        print.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / Float(Int16.max) }
        }
    }

    /// Colours with the average removed and unit length, so a dot product is a correlation.
    /// Nil for a nearly blank frame, which would correlate with anything.
    var unitColors: [Float]? {
        let mean = colors.reduce(0) { $0 + Float($1) } / Float(max(colors.count, 1))
        let centered = colors.map { Float($0) - mean }
        let square = centered.reduce(0) { $0 + $1 * $1 }
        guard square / Float(max(colors.count, 1)) > 36 else { return nil }
        return centered.map { $0 / square.squareRoot() }
    }

    /// Stricter than `hasSamePixels`: no part of the picture may differ visibly, as it would
    /// after adding a caption. Nil for nearly blank pictures.
    func hasNoVisibleDifference(from other: SimilarityFeature.Frame) -> Bool? {
        guard let same = hasSamePixels(as: other) else { return nil }
        return same && zip(colors, other.colors).allSatisfy { abs(Int($0) - Int($1)) <= 24 }
    }

    /// True when the pixels agree, allowing for scaling and recompression.
    func hasSamePixels(as other: SimilarityFeature.Frame) -> Bool? {
        let a = [UInt8](colors), b = [UInt8](other.colors)
        guard a.count == b.count, !a.isEmpty else { return false }
        let count = Double(a.count)
        var absolute = 0.0, sumA = 0.0, sumB = 0.0, squareA = 0.0, squareB = 0.0, product = 0.0
        for index in a.indices {
            let x = Double(a[index]), y = Double(b[index])
            absolute += abs(x - y)
            sumA += x; sumB += y
            squareA += x * x; squareB += y * y; product += x * y
        }
        guard absolute / count <= 5 else { return false }
        let varianceA = squareA / count - (sumA / count) * (sumA / count)
        let varianceB = squareB / count - (sumB / count) * (sumB / count)
        // A nearly blank frame agrees with every other blank frame, so it proves nothing.
        guard varianceA > 36, varianceB > 36 else { return nil }
        let covariance = product / count - (sumA / count) * (sumB / count)
        return covariance / (varianceA * varianceB).squareRoot() >= Self.sameColorCorrelation
    }
}
