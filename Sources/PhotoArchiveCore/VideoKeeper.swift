import Foundation

/// What to do with one version of a video, relative to the best one in its group.
public enum VideoAdvice: String, Codable, Sendable, Equatable {
    /// Holds everything the others have, at least as well.
    case keep
    /// Nothing would be lost by removing this one.
    case redundant
    // The rest say what would be lost, so a person has to decide.
    case hasOtherScenes = "has_other_scenes"
    case isEdited = "is_edited"
    case hasSound = "has_sound"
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
    static func advice(for other: VideoCandidate, keeping kept: VideoCandidate, alignment: VideoAlignment?) -> VideoAdvice {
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
