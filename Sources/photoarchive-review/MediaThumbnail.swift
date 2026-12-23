import AppKit
import QuickLookThumbnailing
import SwiftUI

/// The system thumbnail for a file, or its icon when the system cannot draw one.
struct MediaThumbnail: View {
    let url: URL
    let size: CGFloat
    @Environment(\.displayScale) private var scale
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Rectangle().fill(.quaternary)
            }
        }
        .task(id: url) { image = await ThumbnailLoader.image(for: url, size: size, scale: scale) }
        .accessibilityHidden(true)
    }
}

@MainActor
private enum ThumbnailLoader {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 600
        return cache
    }()

    static func image(for url: URL, size: CGFloat, scale: CGFloat) async -> NSImage? {
        let key = "\(Int(size))|\(url.path)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: size, height: size), scale: scale, representationTypes: .thumbnail
        )
        let image = await withTaskCancellationHandler {
            try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
        if Task.isCancelled { return nil }
        let result = image ?? NSWorkspace.shared.icon(forFile: url.path)
        cache.setObject(result, forKey: key)
        return result
    }
}
