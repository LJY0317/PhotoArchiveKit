import AVFoundation
import CoreLocation
import ImageIO
import PhotoArchiveCore
import SwiftUI
import UniformTypeIdentifiers

/// What a file says about itself, read only while its group is on screen.
struct MediaDetails: Equatable, Sendable {
    var dimensions: String?
    var duration: Double?
    var format: String?
    var camera: String?
    var lens: String?
    var exposure: String?
    var location: String?
    var codec: String?
    var frameRate: Double?
    var isHDR: Bool?
    var hasSound: Bool?
    var created: Date?
    var modified: Date?

    nonisolated static func read(_ url: URL) async -> MediaDetails {
        let type = UTType(filenameExtension: url.pathExtension)
        var details = type?.conforms(to: .image) == true ? image(url) : await video(url)
        let suffix = url.pathExtension.uppercased()
        details.format = type?.conforms(to: .rawImage) == true ? "RAW" : suffix == "JPEG" ? "JPG" : suffix
        let file = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        details.created = file?.creationDate
        details.modified = file?.contentModificationDate
        return details
    }

    private nonisolated static func image(_ url: URL) -> MediaDetails {
        var details = MediaDetails()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let values = CGImageSourceCopyPropertiesAtIndex(
                  source, CGImageSourceGetPrimaryImageIndex(source), nil
              ) as? [CFString: Any]
        else { return details }
        let exif = values[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = values[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = values[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        if let width = values[kCGImagePropertyPixelWidth] as? Int, let height = values[kCGImagePropertyPixelHeight] as? Int {
            // Orientations 5 to 8 are turned by a quarter.
            let isTurned = (values[kCGImagePropertyOrientation] as? Int ?? 1) > 4
            details.dimensions = isTurned ? "\(height) × \(width)" : "\(width) × \(height)"
        }
        details.camera = camera(make: tiff[kCGImagePropertyTIFFMake] as? String, model: tiff[kCGImagePropertyTIFFModel] as? String)
        details.lens = exif[kCGImagePropertyExifLensModel] as? String
        let shutter = (exif[kCGImagePropertyExifExposureTime] as? Double).flatMap { time -> String? in
            guard time > 0 else { return nil }
            return time < 0.5 ? "1/\(Int((1 / time).rounded()))초" : "\(time.formatted(.number.precision(.fractionLength(0...1))))초"
        }
        let exposure = [
            (exif[kCGImagePropertyExifFNumber] as? Double).map { "f/\($0.formatted(.number.precision(.fractionLength(0...1))))" },
            shutter,
            (exif[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first.map { "ISO \($0)" }
        ].compactMap(\.self)
        details.exposure = exposure.isEmpty ? nil : exposure.joined(separator: " · ")
        if let latitude = gps[kCGImagePropertyGPSLatitude] as? Double, let longitude = gps[kCGImagePropertyGPSLongitude] as? Double {
            details.location = coordinates(
                gps[kCGImagePropertyGPSLatitudeRef] as? String == "S" ? -latitude : latitude,
                gps[kCGImagePropertyGPSLongitudeRef] as? String == "W" ? -longitude : longitude
            )
        }
        return details
    }

    private nonisolated static func video(_ url: URL) async -> MediaDetails {
        var details = MediaDetails()
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first else {
            guard let preview = await ExternalVideoPreview.read(url) else { return details }
            details.dimensions = "\(preview.width) × \(preview.height)"
            details.duration = preview.duration
            details.codec = preview.codec?.uppercased()
            details.frameRate = preview.traits.frameRate
            details.isHDR = preview.traits.isHDR
            details.hasSound = preview.traits.hasAudio
            return details
        }
        if let duration = try? await asset.load(.duration).seconds, duration.isFinite { details.duration = duration }
        if let (size, transform, rate, traits, formats) = try? await track.load(
            .naturalSize, .preferredTransform, .nominalFrameRate, .mediaCharacteristics, .formatDescriptions
        ) {
            let shown = size.applying(transform)
            details.dimensions = "\(Int(abs(shown.width))) × \(Int(abs(shown.height)))"
            details.frameRate = Double(rate)
            details.isHDR = traits.contains(.containsHDRVideo)
            details.codec = formats.first.map(codec)
        }
        details.hasSound = (try? await asset.loadTracks(withMediaType: .audio)).map { !$0.isEmpty }
        let metadata = (try? await asset.load(.metadata)) ?? []
        func text(_ identifiers: [AVMetadataIdentifier]) async -> String? {
            for item in metadata where item.identifier.map(identifiers.contains) == true {
                if let value = try? await item.load(.stringValue) { return value }
            }
            return nil
        }
        details.camera = camera(
            make: await text([.quickTimeMetadataMake, .quickTimeUserDataMake, .commonIdentifierMake]),
            model: await text([.quickTimeMetadataModel, .quickTimeUserDataModel, .commonIdentifierModel])
        )
        if let place = await text([.quickTimeMetadataLocationISO6709, .quickTimeUserDataLocationISO6709]) {
            // Written as ±latitude±longitude, optionally followed by an altitude.
            let numbers = place.matches(of: /[+-][0-9.]+/).compactMap { Double($0.output) }
            if numbers.count >= 2 { details.location = coordinates(numbers[0], numbers[1]) }
        }
        return details
    }

    /// Named by type, because the name written in a file differs between containers for the same codec.
    private nonisolated static func codec(_ format: CMFormatDescription) -> String {
        let type = CMFormatDescriptionGetMediaSubType(format)
        let code = String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: type >> $0) }, as: UTF8.self)
        return switch code {
        case "avc1", "avc3": "H.264"
        case "hvc1", "hev1", "dvh1", "dvhe": "HEVC"
        case "mp4v": "MPEG-4"
        case "s263", "h263": "H.263"
        case "jpeg", "mjpa", "mjpb", "dmb1": "Motion JPEG"
        case "av01": "AV1"
        case _ where code.hasPrefix("ap"): "ProRes"
        default:
            CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_FormatName) as? String
                ?? code.trimmingCharacters(in: .whitespaces)
        }
    }

    private nonisolated static func camera(make: String?, model: String?) -> String? {
        guard let model = model?.trimmingCharacters(in: .whitespaces), !model.isEmpty else { return make }
        guard let make, make != "Apple", !model.lowercased().hasPrefix(make.lowercased()) else { return model }
        return "\(make) \(model)"
    }

    private nonisolated static func coordinates(_ latitude: Double, _ longitude: Double) -> String? {
        guard latitude != 0 || longitude != 0 else { return nil }
        let style = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(5))
        return "\(latitude.formatted(style)), \(longitude.formatted(style))"
    }
}

/// The rest of what is known about an item, unfolded on every card of a group at once.
/// Every card lists the same rows in the same order, so a value sits level with its counterpart.
struct ItemInfo: Equatable {
    struct Row: Equatable, Identifiable {
        let label: String
        let value: String
        let differs: Bool
        var id: String { label }
    }

    let rows: [Row]
    /// As many as the item with the most files has, so cards stay equally tall.
    let paths: [String]

    static func compare(
        _ items: [ReviewItem], _ details: [String: MediaDetails], in category: ReviewCategory
    ) -> [String: ItemInfo] {
        let columns = items.map { values($0, details[$0.id], in: category) }
        guard let labels = columns.first?.map(\.0) else { return [:] }
        let isComplete = items.allSatisfy { details[$0.id] != nil }
        let known = labels.indices.filter { row in columns.contains { $0[row].1 != nil } }
        let fileCount = items.map(\.files.count).max() ?? 1
        return Dictionary(uniqueKeysWithValues: zip(items, columns).map { item, column in
            (item.id, ItemInfo(
                rows: known.map { row in
                    Row(
                        label: labels[row],
                        value: column[row].1 ?? (isComplete ? "없음" : " "),
                        differs: isComplete && Set(columns.map { $0[row].1 }).count > 1
                    )
                },
                paths: item.files.map { ($0.path as NSString).abbreviatingWithTildeInPath }
                    + Array(repeating: " ", count: fileCount - item.files.count)
            ))
        })
    }

    /// Only what the card does not already say.
    private static func values(
        _ item: ReviewItem, _ details: MediaDetails?, in category: ReviewCategory
    ) -> [(String, String?)] {
        func date(_ value: Date?) -> String? { value?.formatted(date: .numeric, time: .shortened) }
        let photoFacts: [(String, String?)] = category == .similarPhotos
            ? [] : [("형식", details?.format), ("카메라", details?.camera)]
        return photoFacts + [
            ("렌즈", details?.lens),
            ("노출", details?.exposure),
            ("촬영 위치", details?.location),
            ("코덱", details?.codec),
            // Cards of identical files already show it.
            ("추가한 날", category == .duplicates ? nil : date(item.addedAt)),
            ("만든 날", date(details?.created)),
            ("수정한 날", date(details?.modified))
        ]
    }
}

struct ItemInfoView: View {
    let info: ItemInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 4) {
                ForEach(info.rows) { row in
                    GridRow {
                        Text(row.label).foregroundStyle(.secondary)
                        Text(row.value)
                            .fontWeight(row.differs ? .bold : nil)
                            .foregroundStyle(row.differs ? .primary : .secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(row.value)
                    }
                }
            }
            .lineLimit(1)
            .monospacedDigit()
            ForEach(Array(info.paths.enumerated()), id: \.offset) { _, path in
                Text(path)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
                    .truncationMode(.middle)
                    .help(path)
            }
        }
        .font(.callout)
    }
}
