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

    /// What '추천대로 모두 선택' picks. Every screen follows one rule: only what loses nothing.
    var suggestionHelp: String {
        switch self {
        case .duplicates: "'남길 파일'을 뺀 나머지를 선택합니다"
        case .similarPhotos: "'남길 사진'보다 나은 점이 없는 것만 선택합니다"
        case .similarVideos: "'남길 동영상'에 모두 들어 있는 것만 선택합니다"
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
    /// The date comes from Google Takeout's separate file, not from the photo or video.
    let isDateFromGoogle: Bool
    let addedAt: Date?
    var hasSound: Bool?
    var isHDR: Bool?
    var frameRate: Double?
    /// Why this one stands out, such as the suggested keeper or the best quality.
    let highlight: String?
    /// What removing this one would lose, or that nothing would be lost.
    let note: String?
    /// Why it cannot be moved. Nil when it can.
    let lockReason: String?
    let isSuggestedForCleanup: Bool

    var dateLine: String {
        captureDate.map { "\($0) · \(isDateFromGoogle ? "Google 기록" : "파일에 기록됨")" } ?? "촬영 날짜 없음"
    }

    static func text(duration: Double) -> String {
        Duration.seconds(duration).formatted(.time(pattern: .minuteSecond))
    }
}

/// One short piece of information on a card. Values that differ within a group stand out.
struct ReviewFact: Hashable {
    enum Kind: Hashable { case dimensions, duration, size, copies, format, camera, location, sound, hdr, frameRate, added, date }

    let kind: Kind
    let text: String

    init?(_ kind: Kind, _ text: String?) {
        guard let text else { return nil }
        self.kind = kind
        self.text = text
    }
}

extension ReviewItem {
    /// The lines of facts on a card. What nobody could read yet is left out.
    func facts(_ details: MediaDetails?, in category: ReviewCategory) -> [[ReviewFact]] {
        let frameRate = frameRate ?? details?.frameRate
        let traits: [ReviewFact?] = switch category {
        case .duplicates:
            [.init(.added, addedAt.map { "추가한 날 \($0.formatted(date: .numeric, time: .shortened))" })]
        case .similarPhotos:
            details.map {
                [.init(.format, $0.format), .init(.camera, $0.camera ?? "카메라 정보 없음"),
                 .init(.location, $0.location == nil ? "위치 없음" : "위치 있음")]
            } ?? []
        case .similarVideos:
            [.init(.sound, (hasSound ?? details?.hasSound).map { $0 ? "소리 있음" : "소리 없음" }),
             .init(.hdr, (isHDR ?? details?.isHDR) == true ? "HDR" : nil),
             .init(.frameRate, frameRate.flatMap { $0 > 0 ? "초당 \(Int($0.rounded()))프레임" : nil })]
        }
        return [
            [.init(.dimensions, dimensions ?? details?.dimensions),
             .init(.duration, (duration ?? details?.duration).map(Self.text(duration:))),
             .init(.size, byteSize.formatted(.byteCount(style: .file))),
             .init(.copies, files.count > (isLivePhoto ? 2 : 1) ? "사본 포함 파일 \(files.count)개" : nil)],
            traits,
            [.init(.date, dateLine)]
        ].map { $0.compactMap(\.self) }
    }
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
        let copiesPerRoot = Dictionary(grouping: item.copies.compactMap(\.primaryResource?.rootID)) { $0 }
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
                isDateFromGoogle: primary.captureTime?.source == .googleTakeoutPhotoTakenTime,
                addedAt: primary.addedAt,
                highlight: copy.isKeeper ? "남길 파일" : nil,
                note: copy.isKeeper ? Self.keepReason(item.rationale, purpose: primary.rootUsageRole.userPurpose) : nil,
                // An archive copy may only go when the same archive folder holds another one.
                lockReason: primary.rootUsageRole.userPurpose == .archive
                    && (copiesPerRoot[primary.rootID]?.count ?? 0) > 1
                    ? nil : Self.lockReason([primary.rootUsageRole.userPurpose]),
                isSuggestedForCleanup: !copy.isKeeper
            )
        }
        guard items.count > 1 else { return nil }
        self.init(
            id: item.id,
            title: items[0].name,
            kindLabel: nil,
            explanation: "내용이 완전히 같은 파일입니다.",
            items: items
        )
    }

    init(similar group: SimilarMediaGroup, report: ScanReport, rootPaths: [String: String]) {
        let noun = group.mediaKind == .video ? "동영상" : "사진"
        let (kindLabel, explanation) = switch group.kind {
        case .sameContent:
            ("크기·형식만 다름", "같은 \(noun)이 다른 크기나 형식으로 저장되어 있습니다.")
        case .sameFootage:
            ("길이·편집이 다름", "길이나 편집이 다른 같은 동영상입니다.")
        case .sameMoment:
            ("연속·비슷한 장면", "짧은 시간 안에 찍은 비슷한 \(noun)입니다. 서로 다른 장면이라 추천하지 않습니다.")
        }
        let purposes = Dictionary(uniqueKeysWithValues: report.roots.map { ($0.rootID, $0.usageRole.userPurpose) })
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
                    isDateFromGoogle: primary.captureTime?.source == .googleTakeoutPhotoTakenTime,
                    addedAt: primary.addedAt,
                    hasSound: member.videoTraits?.hasAudio,
                    isHDR: member.videoTraits?.isHDR,
                    frameRate: member.videoTraits?.frameRate,
                    highlight: member.advice == .keep ? "남길 \(noun)"
                        : member.isBestQuality && group.kind != .sameMoment ? "가장 좋은 화질" : nil,
                    note: member.advice == .keep ? Self.keepReason(member, in: group)
                        : member.advice.flatMap { Self.note($0, isVideo: group.mediaKind == .video) },
                    lockReason: SimilarMediaCleanupExecutor.canMove(member, in: report)
                        ? nil : Self.lockReason(member.resources.compactMap { purposes[$0.rootID] }),
                    isSuggestedForCleanup: member.advice == .redundant
                )
            }
        )
    }

    /// Why this copy rather than another, although every copy has the same content.
    private static func keepReason(
        _ rationale: DuplicateReviewPresentationRationale, purpose: RootUserPurpose
    ) -> String? {
        switch rationale {
        case .protectedOrPreferredRoot:
            switch purpose {
            case .standard: "원래 보관하던 폴더에 있어서 남김"
            case .archive: "우선 보관 폴더로 설정되어 있어서 남김"
            case .readOnly: "잠금 폴더로 설정되어 있어서 남김"
            }
        case .strongerCaptureEvidence: "촬영 날짜가 더 확실해서 남김"
        case .cleanerFilename: "이름에 사본 표시가 없어서 남김"
        case .recognizableFilename: "원래 파일 이름이라서 남김"
        case .earlierDateAdded: "먼저 추가되어서 남김"
        case .matchingParentFolder: "폴더 이름이 알맞아서 남김"
        case .shallowerPath: "더 찾기 쉬운 폴더에 있어서 남김"
        case .completeLivePhotoOccurrence, .clearerLivePhotoStructure: "Live Photo가 온전해서 남김"
        case .deterministicTieBreak: "차이가 없어 하나를 고름"
        case .sourceSemantics: nil
        }
    }

    private static func keepReason(_ kept: SimilarMediaMember, in group: SimilarMediaGroup) -> String {
        let others = group.members.filter { $0.advice == .redundant }
        if let duration = kept.duration, others.contains(where: { ($0.duration ?? duration) < duration - 0.5 }) {
            return "잘린 장면이 없어서 남김"
        }
        if others.contains(where: { $0.pixelCount < kept.pixelCount }) { return "크기가 가장 커서 남김" }
        return "화질이나 정보가 가장 온전해서 남김"
    }

    private static func lockReason(_ purposes: [RootUserPurpose]) -> String? {
        if purposes.contains(.standard) { return nil }
        return purposes.contains(.archive) ? "우선 보관 폴더" : "잠금 폴더"
    }

    private static func note(_ advice: KeepAdvice, isVideo: Bool) -> String? {
        switch advice {
        case .keep: nil
        case .redundant: isVideo ? "남길 동영상에 모두 들어 있음" : "남길 사진보다 나은 점이 없음"
        case .hasOtherScenes: "여기에만 있는 장면이 있음"
        case .isEdited: isVideo ? "화면이나 색이 다름" : "보정이나 글자 등 모습이 다름"
        case .isOtherFormat: "크기는 비슷하고 형식이 다름"
        case .hasMotion: "이쪽만 Live Photo임"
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
        // The clock time where it was taken: read and written in one zone, so it never shifts.
        if let local = time.localTimestamp,
           let date = try? Date(String(local.prefix(19)) + "Z", strategy: .iso8601) {
            var style = Date.FormatStyle(date: .numeric, time: .shortened)
            style.timeZone = .gmt
            return date.formatted(style)
        }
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
            return "선택한 파일 중 우선 보관이나 잠금 폴더에 있어 옮길 수 없는 파일이 있습니다. 다른 사본을 골라 주세요."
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
