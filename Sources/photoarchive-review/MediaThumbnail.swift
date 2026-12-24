import AppKit
import PhotoArchiveCore
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// The system thumbnail for a file, a frame of a video macOS cannot open, or else the file's icon.
struct MediaThumbnail: View {
    let url: URL
    let size: CGFloat
    /// Crops pictures to the shape of the view. Icons always stay whole.
    var fills = false
    @Environment(\.displayScale) private var scale
    @State private var thumbnail: Thumbnail?

    var body: some View {
        ZStack {
            if let thumbnail {
                let image = Image(nsImage: thumbnail.image).resizable()
                if fills, !thumbnail.isIcon {
                    Color.clear.overlay { image.scaledToFill() }.clipped()
                } else {
                    image.scaledToFit()
                }
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url) { thumbnail = await ThumbnailLoader.thumbnail(for: url, size: size, scale: scale) }
        .accessibilityHidden(true)
    }
}

private final class Thumbnail {
    let image: NSImage
    let isIcon: Bool

    init(_ image: NSImage, isIcon: Bool = false) {
        self.image = image
        self.isIcon = isIcon
    }
}

@MainActor
private enum ThumbnailLoader {
    private static let cache: NSCache<NSString, Thumbnail> = {
        let cache = NSCache<NSString, Thumbnail>()
        cache.totalCostLimit = 400 << 20
        return cache
    }()

    static func thumbnail(for url: URL, size: CGFloat, scale: CGFloat) async -> Thumbnail? {
        let key = "\(Int(size))|\(url.path)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: size, height: size), scale: scale, representationTypes: .thumbnail
        )
        var thumbnail = await withTaskCancellationHandler {
            (try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage).map { Thumbnail($0) }
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
        if thumbnail == nil, !Task.isCancelled, UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) != true {
            thumbnail = await ExternalVideoPreview.image(of: url, maxPixelSize: Int(size * scale))
                .map { Thumbnail(NSImage(cgImage: $0, size: .zero)) }
        }
        if Task.isCancelled { return nil }
        let result = thumbnail ?? Thumbnail(NSWorkspace.shared.icon(forFile: url.path), isIcon: true)
        let pixels = result.image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        cache.setObject(result, forKey: key, cost: max(pixels, 1) * 4)
        return result
    }
}
