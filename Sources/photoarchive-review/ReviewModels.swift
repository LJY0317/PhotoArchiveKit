import Foundation
import PhotoArchiveCore

/// One screen of review work. Each shows groups of items where at least one stays.
enum ReviewCategory: String, CaseIterable, Identifiable {
    case duplicates, similarPhotos, similarVideos

    var id: Self { self }

    var title: String {
        switch self {
        case .duplicates: "똑같은 파일"
        case .similarPhotos: "비슷한 사진"
        case .similarVideos: "비슷한 동영상"
        }
    }

    var symbol: String {
        switch self {
        case .duplicates: "square.on.square"
        case .similarPhotos: "photo.stack"
        case .similarVideos: "film.stack"
        }
    }

    var isSimilar: Bool { self != .duplicates }
}

/// One choice within a group: a photo, a video, or a whole Live Photo.
struct ReviewItem: Identifiable, Equatable {
    let id: String
    let name: String
    let folder: String
    let files: [URL]
    let previewURL: URL
    let isLivePhoto: Bool
    let byteSize: Int64
    let dimensions: String?
    let duration: Double?
    let captureDate: String?
    /// Why this one stands out, such as the suggested keeper or the best quality.
    let highlight: String?
    /// What removing this one would lose, or that nothing would be lost.
    let note: String?
    /// Why it cannot be moved. Nil when it can.
    let lockReason: String?
    let isSuggestedForCleanup: Bool
}

struct ReviewGroup: Identifiable, Equatable {
    let id: String
    let title: String
    /// Tells apart the two kinds of similar groups in the list.
    let kindLabel: String?
    let explanation: String
    let items: [ReviewItem]

    var movableItems: [ReviewItem] { items.filter { $0.lockReason == nil } }
}

extension ReviewGroup {
    init?(duplicate item: DuplicateReviewPresentationItem) {
        guard item.decision == .automaticRedundant, item.copies.count > 1 else { return nil }
        let items = item.copies.compactMap { copy -> ReviewItem? in
            guard let primary = copy.primaryResource else { return nil }
            return ReviewItem(
                id: copy.id,
                name: primary.fileName,
                folder: Self.folder(root: primary.rootLabel, path: primary.relativePath),
                files: copy.resources.map(\.fileURL),
                previewURL: primary.fileURL,
                isLivePhoto: copy.isCompleteLivePhotoOccurrence,
                byteSize: copy.totalByteSize,
                dimensions: nil,
                duration: nil,
                captureDate: primary.captureTime.flatMap(Self.dateText),
                highlight: copy.isKeeper ? "남길 파일" : nil,
                note: nil,
                lockReason: primary.rootUsageRole.userPurpose == .readOnly ? "읽기 전용 폴더" : nil,
                isSuggestedForCleanup: !copy.isKeeper
            )
        }
        guard items.count > 1 else { return nil }
        self.init(
            id: item.id,
            title: items[0].name,
            kindLabel: nil,
            explanation: "내용이 완전히 같은 파일입니다. 하나만 있어도 잃는 것이 없습니다.",
            items: items
        )
    }

    init(similar group: SimilarMediaGroup, report: ScanReport, rootPaths: [String: String]) {
        let noun = group.mediaKind == .video ? "동영상" : "사진"
        let (kindLabel, explanation) = switch group.kind {
        case .sameContent:
            ("크기·형식만 다름", "같은 \(noun)이 다른 크기나 형식으로 저장되어 있습니다.")
        case .sameFootage:
            ("길이·편집이 다름", "같은 촬영에서 나온 동영상입니다. 일부를 잘라냈거나 화면을 편집한 것이 섞여 있습니다.")
        case .sameMoment:
            ("연속·비슷한 장면", "짧은 시간 안에 찍은 비슷한 \(noun)입니다. 서로 다른 장면일 수 있으니 직접 비교해 고르세요.")
        }
        self.init(
            id: group.id,
            title: group.members[0].representative.fileName,
            kindLabel: kindLabel,
            explanation: explanation,
            items: group.members.map { member in
                let primary = member.representative
                func url(_ resource: ScannedResourceReport) -> URL {
                    URL(fileURLWithPath: rootPaths[resource.rootID] ?? "/").appendingPathComponent(resource.relativePath)
                }
                return ReviewItem(
                    id: member.assetID,
                    name: primary.fileName,
                    folder: Self.folder(root: primary.rootLabel, path: primary.relativePath),
                    files: member.resources.map(url),
                    previewURL: url(primary),
                    isLivePhoto: member.isLivePhoto,
                    byteSize: member.resources.reduce(0) { $0 + $1.byteSize },
                    dimensions: "\(member.pixelWidth) × \(member.pixelHeight)",
                    duration: member.duration,
                    captureDate: primary.captureTime.flatMap(Self.dateText),
                    highlight: member.advice == .keep ? "남길 동영상"
                        : member.isBestQuality && group.kind != .sameMoment ? "가장 좋은 화질" : nil,
                    note: member.advice.flatMap(Self.note),
                    lockReason: SimilarMediaCleanupExecutor.canMove(member, in: report) ? nil : "보관 중인 파일",
                    isSuggestedForCleanup: member.advice == .redundant
                )
            }
        )
    }

    private static func note(_ advice: VideoAdvice) -> String? {
        switch advice {
        case .keep: nil
        case .redundant: "남길 동영상에 모두 들어 있음"
        case .hasOtherScenes: "여기에만 있는 장면이 있음"
        case .isEdited: "화면이나 색이 다름"
        case .hasSound: "이쪽에만 소리가 있음"
        case .hasBetterPicture: "이쪽 화질이 더 좋음"
        case .hasOriginalDetails: "이쪽에만 촬영 정보가 있음"
        }
    }

    private static func folder(root: String, path: String) -> String {
        ([root] + (path as NSString).deletingLastPathComponent.split(separator: "/").map(String.init))
            .joined(separator: " › ")
    }

    private static func dateText(_ time: CaptureTime) -> String? {
        guard time.confidence != .fallback, time.confidence != .unknown else { return nil }
        if let local = time.localTimestamp { return String(local.prefix(16)).replacingOccurrences(of: "T", with: " ") }
        return time.instant?.formatted(date: .numeric, time: .shortened)
    }
}

enum UserMessage {
    /// Core errors are written for the command line; the ones a person can meet here get plain Korean.
    static func text(for error: Error) -> String {
        switch error {
        case SimilarMediaCleanupError.noItemWouldRemain:
            return "묶음마다 적어도 하나는 남겨야 합니다."
        case SimilarMediaCleanupError.protectedItem, DuplicateReviewCleanupError.rootRoleDisallowsCleanup,
             DuplicateReviewCleanupError.nonRedundantCleanupDisallowed:
            return "선택한 파일 중 보관용이거나 읽기 전용이라 옮길 수 없는 파일이 있습니다. 다른 사본을 골라 주세요."
        case DuplicateReviewCleanupError.sourceChanged, QuarantineError.sourceChanged,
             DuplicateReviewCleanupError.missingCatalogEvidence, DuplicateReviewCleanupError.sessionMismatch,
             SimilarMediaCleanupError.sessionMismatch:
            return "검사한 뒤에 바뀐 파일이 있어 아무것도 옮기지 않았습니다. 폴더를 다시 검사해 주세요."
        case DuplicateReviewCleanupError.rootIdentityChanged, DuplicateReviewCleanupError.missingRoot:
            return "폴더에 연결할 수 없거나 다른 디스크가 연결되어 있어 아무것도 옮기지 않았습니다."
        case DuplicateReviewCleanupError.moveFailed:
            return "파일을 옮기지 못해 모두 원래 자리로 되돌렸습니다."
        case DuplicateReviewCleanupError.rollbackFailed:
            return "옮기는 중 문제가 생겼고 일부 파일을 되돌리지 못했습니다. 휴지통에서 파일을 확인해 주세요."
        case QuarantineError.targetDoesNotExist, QuarantineError.targetIsNotDirectory,
             PhotoArchiveSettingsError.customQuarantineDoesNotExist:
            return "정리한 파일을 보낼 폴더를 찾을 수 없습니다. 설정에서 다시 지정해 주세요."
        case QuarantineError.targetOverlapsSource:
            return "정리한 파일을 보낼 폴더가 검사하는 폴더와 겹칩니다. 설정에서 다른 폴더를 지정해 주세요."
        default:
            return error.localizedDescription
        }
    }
}
