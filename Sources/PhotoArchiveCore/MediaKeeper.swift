import Foundation
import UniformTypeIdentifiers

/// What to do with one version of a photo or video, relative to the best one in its group.
public enum KeepAdvice: String, Codable, Sendable, Equatable {
    /// Holds everything the others have, at least as well.
    case keep
    /// Nothing would be lost by removing this one.
    case redundant
    // The rest say what would be lost, so a person has to decide.
    case hasOtherScenes = "has_other_scenes"
    case isEdited = "is_edited"
    /// As large as the other, but in a format that cannot be ranked against it, or a RAW file.
    case isOtherFormat = "is_other_format"
    case hasSound = "has_sound"
    case hasMotion = "has_motion"
    case hasBetterPicture = "has_better_picture"
    case hasOriginalDetails = "has_original_details"
}

struct VideoCandidate {
    let pixelCount: Int
    let traits: VideoTraits
    let hasDate: Bool
}

/// Completeness first, then sound, then picture quality: a lower resolution can still be
/// watched, but a scene that was cut off cannot be brought back.
enum VideoKeeper {
    /// Nil alignment means the two were never shown to share footage.
    static func advice(for other: VideoCandidate, keeping kept: VideoCandidate, alignment: VideoAlignment?) -> KeepAdvice {
        guard let alignment, alignment.firstCoversSecond else { return .hasOtherScenes }
        if !alignment.isSamePicture { return .isEdited }
        if other.traits.hasAudio, !kept.traits.hasAudio { return .hasSound }
        let isWorse = alignment.secondCoversFirst
            ? isBetterPicture(other, than: kept)
            // The longer one must not cost any quality, whichever aspect it is.
            : Double(kept.pixelCount) < Double(other.pixelCount) * 0.95
                || (other.traits.isHDR && !kept.traits.isHDR)
                || isSmoother(other, than: kept)
        if isWorse { return .hasBetterPicture }
        if (other.hasDate && !kept.hasDate) || (other.traits.hasCameraDetails && !kept.traits.hasCameraDetails) {
            return .hasOriginalDetails
        }
        return .redundant
    }

    static func isBetterPicture(_ a: VideoCandidate, than b: VideoCandidate) -> Bool {
        if a.pixelCount != b.pixelCount { return a.pixelCount > b.pixelCount }
        if a.traits.isHDR != b.traits.isHDR { return a.traits.isHDR }
        return isSmoother(a, than: b)
    }

    /// Frame rates wobble slightly between copies; only a real difference counts.
    private static func isSmoother(_ a: VideoCandidate, than b: VideoCandidate) -> Bool {
        a.traits.frameRate > b.traits.frameRate * 1.1
    }
}

package struct PhotoCandidate {
    package let pixelCount: Int
    package let byteSize: Int64
    package let type: UTType?
    package let isLivePhoto: Bool
    package let hasDate: Bool
    /// The date is written in the file itself, not only in a provider's sidecar.
    package let hasCameraDate: Bool

    package init(
        pixelCount: Int, byteSize: Int64, type: UTType?, isLivePhoto: Bool, hasDate: Bool, hasCameraDate: Bool
    ) {
        self.pixelCount = pixelCount
        self.byteSize = byteSize
        self.type = type
        self.isLivePhoto = isLivePhoto
        self.hasDate = hasDate
        self.hasCameraDate = hasCameraDate
    }

    private var isRaw: Bool { type?.conforms(to: .rawImage) ?? false }

    /// Only for files that show the same picture.
    package func advice(keeping kept: PhotoCandidate) -> KeepAdvice {
        if isRaw != kept.isRaw { return .isOtherFormat }
        if isLivePhoto, !kept.isLivePhoto { return .hasMotion }
        if pixelCount > kept.pixelCount { return .hasBetterPicture }
        if pixelCount == kept.pixelCount {
            // Nothing tells whether the HEIC or the JPEG was the original.
            if type != kept.type { return .isOtherFormat }
            // Within one format, more bytes mean less compression.
            if byteSize > kept.byteSize { return .hasBetterPicture }
        }
        if (hasDate && !kept.hasDate) || (hasCameraDate && !kept.hasCameraDate) { return .hasOriginalDetails }
        return .redundant
    }
}
