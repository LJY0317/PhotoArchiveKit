import Foundation
import UniformTypeIdentifiers

struct SupportedFileType: Sendable, Equatable {
    let mediaKind: MediaKind
}

/// Decides what counts as media from the type system macOS already maintains, so
/// new camera RAW and image formats are recognized without editing a list here.
/// The small tables only cover what the system does not declare or declares in a
/// way that is wrong for a photo library.
enum SupportedFileTypes {
    private static let sidecarExtensions: Set<String> = ["json", "xmp", "aae"]

    /// Containers macOS does not declare as movies on every supported release.
    private static let additionalVideoExtensions: Set<String> = [
        "3g2", "3gp", "avi", "divx", "flv", "insv", "lrv", "m2t", "m2ts", "mkv", "mod",
        "mpeg", "mpg", "mts", "mxf", "ogv", "tod", "vob", "webm", "wmv"
    ]

    private static let additionalImageExtensions: Set<String> = [
        "3fr", "arw", "avif", "cr2", "cr3", "crw", "dcr", "dng", "erf", "gpr", "heics", "hif", "iiq",
        "insp", "jfif", "jxl", "mef", "mos", "mrw", "nef", "nrw", "orf", "pef", "raf", "raw", "rw2",
        "rwl", "sr2", "srf", "srw", "webp", "x3f"
    ]

    /// Artwork, documents and source code that a type lookup would call media.
    private static let nonPhotographicExtensions: Set<String> = [
        "ai", "eps", "icns", "ico", "pdf", "svg", "svgz", "ts"
    ]

    private static let photoLibraryExtensions: Set<String> = [
        "aplibrary", "migratedaplibrary", "migratedphotolibrary", "photolibrary", "photoslibrary"
    ]

    static func classify(url: URL) -> SupportedFileType? {
        classify(fileExtension: url.pathExtension)
    }

    static func classify(fileExtension: String) -> SupportedFileType? {
        let ext = fileExtension.lowercased()
        guard !ext.isEmpty, !nonPhotographicExtensions.contains(ext) else { return nil }
        if sidecarExtensions.contains(ext) { return SupportedFileType(mediaKind: .sidecar) }
        if additionalImageExtensions.contains(ext) { return SupportedFileType(mediaKind: .image) }
        if additionalVideoExtensions.contains(ext) { return SupportedFileType(mediaKind: .video) }
        guard let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .image) { return SupportedFileType(mediaKind: .image) }
        if type.conforms(to: .movie) { return SupportedFileType(mediaKind: .video) }
        return nil
    }

    static func isPhotoLibraryPackage(_ url: URL) -> Bool {
        photoLibraryExtensions.contains(url.pathExtension.lowercased())
    }
}

struct RootDescriptor: Sendable {
    let id: String
    let label: String
    let kind: SourceRootKind
    let usageRole: RootUsageRole
    let provenance: SourceProvenance
    let url: URL
    let markerKey: String?
}

struct PendingFile: Sendable {
    let root: RootDescriptor
    let url: URL
    let relativePath: String
    let type: SupportedFileType
    let byteSize: Int64
    let modifiedAt: Date?
    let createdAt: Date?
    let addedAt: Date?
    let fileSystemIdentifier: String?
}

struct ProbedResource: Sendable {
    let root: RootDescriptor
    let url: URL
    let relativePath: String
    let fileName: String
    let fileExtension: String
    let mediaKind: MediaKind
    let byteSize: Int64
    let modifiedAt: Date?
    let addedAt: Date?
    let fileSystemIdentifier: String?
    var captureTime: CaptureTime?
    let probeCaptureTime: CaptureTime?
    var rawLivePhotoIdentifier: String?
    let livePhotoTimedMetadataStatus: LivePhotoTimedMetadataStatus
    let metadataProbeFailed: Bool
    var exactHash: Data?
    var persistentResourceID: String?
    var persistentAssetID: String?
    var identifierFingerprint: Data?
}

struct AssetAssembly: Sendable {
    let fingerprint: Data
    let resources: [ProbedResource]
}

struct StandaloneAsset: Sendable {
    let resource: ProbedResource
}

struct InternalDuplicateGroup: Sendable {
    let contentHash: Data
    let resources: [ProbedResource]
}

struct InternalEventAsset: Sendable {
    let assetID: String
    let captureInstant: Date
    let localDay: String?
}
