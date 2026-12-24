import Accelerate
import Foundation
import UniformTypeIdentifiers

public enum SimilarMediaKind: String, Codable, Sendable, CaseIterable {
    /// The same picture or video saved at another size, quality or format.
    case sameContent = "same_content"
    /// Versions of one recording that differ in length or editing. Videos only.
    case sameFootage = "same_footage"
    /// Different shots of one moment: bursts, retakes and edited versions.
    case sameMoment = "same_moment"
}

public enum SimilaritySensitivity: String, Codable, Sendable, CaseIterable {
    case strict, standard, broad

    /// Feature-print distances: with a close capture time, and within a few seconds.
    fileprivate var limits: (sameMoment: Float, sameSeconds: Float) {
        switch self {
        case .strict: return (0.22, 0.32)
        case .standard: return (0.32, 0.45)
        case .broad: return (0.42, 0.55)
        }
    }
}

public struct SimilarMediaMember: Sendable, Equatable, Identifiable {
    public let assetID: String
    /// Every physical file of this item, including a Live Photo's video and exact copies.
    public let resources: [ScannedResourceReport]
    public let representative: ScannedResourceReport
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let duration: Double?
    public let isLivePhoto: Bool
    public let videoTraits: VideoTraits?
    /// Highest quality in the group. A viewing aid, never authority to remove the others.
    public internal(set) var isBestQuality: Bool
    /// Present for versions of one picture or recording, not for different shots of one moment.
    public internal(set) var advice: KeepAdvice?

    public var id: String { assetID }
    public var pixelCount: Int { pixelWidth * pixelHeight }
}

public struct SimilarMediaGroup: Sendable, Equatable, Identifiable {
    public let id: String
    public let kind: SimilarMediaKind
    public let mediaKind: MediaKind
    public let members: [SimilarMediaMember]

    /// The version that makes at least one other redundant.
    public var recommendedAssetID: String? { members.first { $0.advice == .keep }?.assetID }
}

public struct SimilarMediaReport: Sendable, Equatable {
    public let sessionID: String
    public let groups: [SimilarMediaGroup]
    public let analyzedCount: Int
    public let reusedCount: Int
    public let unreadableCount: Int
}

public struct AgentSafeSimilarMediaReport: Codable, Sendable, Equatable {
    public struct Group: Codable, Sendable, Equatable {
        public let groupID: String
        public let kind: SimilarMediaKind
        public let mediaKind: MediaKind
        public let assetIDs: [String]
        public let recommendedAssetID: String?
    }

    public let schemaVersion: Int
    public let privacyMode: String
    public let sessionID: String
    public let analyzedCount: Int
    public let reusedCount: Int
    public let unreadableCount: Int
    public let groupCounts: [String: Int]
    public let groups: [Group]?
    public let filesModified: Bool

    public init(report: SimilarMediaReport, includeGroups: Bool = true) {
        schemaVersion = 1
        privacyMode = "agent_safe"
        sessionID = report.sessionID
        analyzedCount = report.analyzedCount
        reusedCount = report.reusedCount
        unreadableCount = report.unreadableCount
        groupCounts = Dictionary(grouping: report.groups, by: \.kind.rawValue).mapValues(\.count)
        groups = includeGroups ? report.groups.map {
            Group(groupID: $0.id, kind: $0.kind, mediaKind: $0.mediaKind, assetIDs: $0.members.map(\.assetID),
                  recommendedAssetID: $0.recommendedAssetID)
        } : nil
        filesModified = false
    }
}

/// Finds photos and videos that look alike but are not byte-identical.
///
/// Results are for a person to review. Nothing here grants permission to move a file.
public enum SimilarMediaFinder {
    private struct Item {
        let member: SimilarMediaMember
        let feature: SimilarityFeature
        let time: CaptureMoment

        var candidate: VideoCandidate {
            VideoCandidate(
                pixelCount: member.pixelCount,
                traits: feature.traits ?? VideoTraits(hasAudio: false, isHDR: false, frameRate: 0, hasCameraDetails: false),
                hasDate: time.isKnown
            )
        }

        var photo: PhotoCandidate {
            let resource = member.representative
            return PhotoCandidate(
                pixelCount: member.pixelCount,
                byteSize: resource.byteSize,
                type: UTType(filenameExtension: (resource.fileName as NSString).pathExtension),
                isLivePhoto: member.isLivePhoto,
                hasDate: time.isKnown,
                hasCameraDate: time.isKnown && resource.captureTime?.source == .exifDateTimeOriginal
            )
        }
    }

    private struct CaptureMoment {
        let instant: Double?
        let local: Double?

        init(_ capture: CaptureTime?) {
            guard let capture, capture.confidence != .fallback, capture.confidence != .unknown else {
                instant = nil
                local = nil
                return
            }
            instant = capture.instant?.timeIntervalSince1970
            local = capture.localTimestamp.flatMap(Self.parse)
        }

        var isKnown: Bool { instant != nil || local != nil }

        func gap(to other: CaptureMoment) -> Double? {
            if let instant, let otherInstant = other.instant { return abs(instant - otherInstant) }
            if let local, let otherLocal = other.local { return abs(local - otherLocal) }
            return nil
        }

        /// Different sub-seconds are different frames of a burst; a missing one says nothing.
        func isDifferentShot(from other: CaptureMoment) -> Bool {
            guard let gap = gap(to: other), gap > 0.001 else { return false }
            if gap >= 1 { return true }
            func hasFraction(_ value: Double?) -> Bool {
                value.map { abs($0 - $0.rounded()) > 0.001 } ?? false
            }
            return hasFraction(instant ?? local) && hasFraction(other.instant ?? other.local)
        }

        private static func parse(_ text: String) -> Double? {
            // Only the difference between two local times matters, so any fixed zone works.
            let parts = text.split(whereSeparator: { "-:T+Z".contains($0) }).map(String.init)
            guard parts.count >= 6,
                  let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
                  let hour = Int(parts[3]), let minute = Int(parts[4]), let second = Double(parts[5])
            else { return nil }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            return calendar.date(from: DateComponents(
                year: year, month: month, day: day, hour: hour, minute: minute
            )).map { $0.timeIntervalSince1970 + second }
        }
    }

    /// Groups the media of a finished scan. Decoded features are cached per file, and a
    /// cancelled or interrupted run continues from what was already stored.
    public static func find(
        in report: ScanReport,
        sensitivity: SimilaritySensitivity = .standard,
        catalogURL: URL = PhotoArchivePaths.defaultCatalogURL,
        maxConcurrency: Int = min(max(ProcessInfo.processInfo.activeProcessorCount / 2, 1), 6),
        progressHandler: ScanProgressHandler? = nil
    ) async throws -> SimilarMediaReport {
        let catalog = try SQLiteCatalog(url: catalogURL)
        let rootURLs = Dictionary(uniqueKeysWithValues: report.roots.map {
            ($0.rootID, URL(fileURLWithPath: $0.canonicalPath, isDirectory: true))
        })
        let assets = Dictionary(grouping: report.resources.filter {
            $0.assetID != nil && $0.mediaKind != .sidecar
        }) { $0.assetID! }
        let representatives = assets.compactMapValues(representative)

        var features: [String: SimilarityFeature] = [:]
        var pending: [ScannedResourceReport] = []
        var unreadable = 0
        let stored = try catalog.similarityFeatures(engineVersion: SimilarityFeature.version)
        for resource in representatives.values {
            if let known = stored[resource.resourceID] {
                if let feature = known.payload.flatMap(SimilarityFeature.decode) {
                    features[resource.resourceID] = feature
                } else {
                    unreadable += 1
                }
            } else {
                pending.append(resource)
            }
        }
        let reused = representatives.count - pending.count
        progressHandler?(ScanProgress(
            stage: .similarity, completedUnitCount: reused, totalUnitCount: representatives.count
        ))

        var completed = reused
        var batch: [(resourceID: String, payload: Data?)] = []
        try await withThrowingTaskGroup(of: (ScannedResourceReport, SimilarityFeature?).self) { group in
            var iterator = pending.makeIterator()
            func addNext() {
                guard let resource = iterator.next(), let root = rootURLs[resource.rootID] else { return }
                let url = root.appendingPathComponent(resource.relativePath)
                group.addTask(priority: .utility) {
                    (resource, await SimilarityFeature.make(for: url, kind: resource.mediaKind))
                }
            }
            for _ in 0..<max(1, maxConcurrency) { addNext() }
            while let (resource, feature) = try await group.next() {
                try Task.checkCancellation()
                if let feature {
                    features[resource.resourceID] = feature
                } else {
                    unreadable += 1
                }
                // A video that only ffmpeg could open is worth another try once it is installed.
                if feature != nil || resource.mediaKind == .image || ExternalVideoTool.ffmpeg != nil {
                    batch.append((resource.resourceID, try feature?.encoded()))
                }
                if batch.count >= 128 {
                    try catalog.storeSimilarityFeatures(batch, engineVersion: SimilarityFeature.version)
                    batch.removeAll(keepingCapacity: true)
                }
                completed += 1
                progressHandler?(ScanProgress(
                    stage: .similarity, completedUnitCount: completed, totalUnitCount: representatives.count
                ))
                addNext()
            }
        }
        try catalog.storeSimilarityFeatures(batch, engineVersion: SimilarityFeature.version)

        let items = representatives.compactMap { assetID, resource -> Item? in
            guard let feature = features[resource.resourceID], !feature.frames.isEmpty else { return nil }
            let resources = assets[assetID]!
            return Item(
                member: SimilarMediaMember(
                    assetID: assetID,
                    resources: resources.sorted { ($0.rootLabel, $0.relativePath) < ($1.rootLabel, $1.relativePath) },
                    representative: resource,
                    pixelWidth: feature.pixelWidth,
                    pixelHeight: feature.pixelHeight,
                    duration: feature.duration,
                    isLivePhoto: resources.contains { $0.role == .pairedVideo } && resources.contains { $0.role == .photo },
                    videoTraits: feature.traits,
                    isBestQuality: false
                ),
                feature: feature,
                time: CaptureMoment(resource.captureTime)
            )
        }
        let photos = items.filter { $0.member.representative.mediaKind == .image }.sorted(by: hasBetterQuality)
        let videos = items.filter { $0.member.representative.mediaKind == .video }.sorted(by: hasBetterQuality)
        try Task.checkCancellation()
        let groups = try groups(photos, .image, links: photoLinks(photos, sensitivity: sensitivity))
            + (try await videoGroups(videos, sensitivity: sensitivity))
        return SimilarMediaReport(
            sessionID: report.sessionID,
            groups: groups,
            analyzedCount: representatives.count,
            reusedCount: reused,
            unreadableCount: unreadable
        )
    }

    private static func representative(_ resources: [ScannedResourceReport]) -> ScannedResourceReport? {
        func rank(_ resource: ScannedResourceReport) -> Int { resource.mediaKind == .image ? 0 : 1 }
        return resources.min {
            // Among identical copies the shortest name is usually the original, not "name copy".
            (rank($0), $0.fileName.count, $0.rootID, $0.relativePath)
                < (rank($1), $1.fileName.count, $1.rootID, $1.relativePath)
        }
    }

    private static func hasBetterQuality(_ lhs: Item, _ rhs: Item) -> Bool {
        let first = lhs.candidate, second = rhs.candidate
        if VideoKeeper.isBetterPicture(first, than: second) { return true }
        if VideoKeeper.isBetterPicture(second, than: first) { return false }
        if first.traits.hasCameraDetails != second.traits.hasCameraDetails { return first.traits.hasCameraDetails }
        if lhs.member.pixelCount != rhs.member.pixelCount { return lhs.member.pixelCount > rhs.member.pixelCount }
        if lhs.member.isLivePhoto != rhs.member.isLivePhoto { return lhs.member.isLivePhoto }
        let left = lhs.member.representative, right = rhs.member.representative
        if left.byteSize != right.byteSize { return left.byteSize > right.byteSize }
        return left.resourceID < right.resourceID
    }

    // MARK: - Comparing

    private struct Link {
        let first: Int
        let second: Int
        let kind: SimilarMediaKind
    }

    private static func photoLinks(_ items: [Item], sensitivity: SimilaritySensitivity) throws -> [Link] {
        let limits = sensitivity.limits
        var links: [Link] = []
        var linked = Set<[Int]>()

        // Same picture at another size or quality: decided by the pixels alone.
        let colored = items.indices.compactMap { index in
            items[index].feature.frames[0].unitColors.map { (index, $0) }
        }
        try forEachPair(colored, minimumDot: Float(SimilarityFeature.Frame.sameColorCorrelation) - 0.001) { a, b, _ in
            guard isSameContent(items[a], items[b]) else { return }
            links.append(Link(first: a, second: b, kind: .sameContent))
            linked.insert([a, b])
        }

        // Another shot of the same moment: similar subject and a close capture time.
        let timed = items.indices.filter { items[$0].time.isKnown }
            .map { ($0, items[$0].feature.frames[0].unitPrint) }
        let widest = max(limits.sameSeconds, limits.sameMoment)
        try forEachPair(timed, minimumDot: 1 - widest * widest / 2) { a, b, dot in
            guard !linked.contains([a, b]), let gap = items[a].time.gap(to: items[b].time) else { return }
            // For unit vectors, distance² = 2 − 2·dot.
            let distance = max(0, 2 - 2 * dot).squareRoot()
            if isSameContent(items[a], items[b]) {
                links.append(Link(first: a, second: b, kind: .sameContent))
            } else if (gap <= 10 && distance <= limits.sameSeconds) || (gap <= 300 && distance <= limits.sameMoment) {
                links.append(Link(first: a, second: b, kind: .sameMoment))
            }
        }
        return links
    }

    private static func isSameContent(_ first: Item, _ second: Item) -> Bool {
        guard hasSameShape(first, second), !first.time.isDifferentShot(from: second.time) else { return false }
        // Nearly blank pictures prove nothing by themselves; an equal capture time decides.
        return first.feature.frames[0].hasSamePixels(as: second.feature.frames[0])
            ?? (first.time.gap(to: second.time) != nil)
    }

    /// Visits every pair whose dot product reaches the minimum, in memory-bounded blocks.
    private static func forEachPair(
        _ vectors: [(index: Int, values: [Float])],
        minimumDot: Float,
        _ body: (Int, Int, Float) -> Void
    ) throws {
        guard vectors.count > 1, let width = vectors.first?.values.count,
              vectors.allSatisfy({ $0.values.count == width })
        else { return }
        let blockSize = 512
        var right = [Float](repeating: 0, count: blockSize * width)
        var dots = [Float](repeating: 0, count: blockSize * blockSize)
        let starts = Array(stride(from: 0, to: vectors.count, by: blockSize))
        for rowStart in starts {
            let rows = min(blockSize, vectors.count - rowStart)
            let left = vectors[rowStart..<rowStart + rows].flatMap(\.values)
            for columnStart in starts where columnStart >= rowStart {
                try Task.checkCancellation()
                let columns = min(blockSize, vectors.count - columnStart)
                let block = vectors[columnStart..<columnStart + columns].flatMap(\.values)
                vDSP_mtrans(block, 1, &right, 1, vDSP_Length(width), vDSP_Length(columns))
                vDSP_mmul(left, 1, right, 1, &dots, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(width))
                for row in 0..<rows {
                    let firstColumn = max(0, rowStart + row + 1 - columnStart)
                    for column in firstColumn..<max(firstColumn, columns) where dots[row * columns + column] >= minimumDot {
                        body(vectors[rowStart + row].index, vectors[columnStart + column].index, dots[row * columns + column])
                    }
                }
            }
        }
    }

    private static func hasSameShape(_ first: Item, _ second: Item) -> Bool {
        let a = Double(first.feature.pixelWidth) / Double(max(first.feature.pixelHeight, 1))
        let b = Double(second.feature.pixelWidth) / Double(max(second.feature.pixelHeight, 1))
        return abs(a - b) <= 0.02 * max(a, b)
    }

    /// Different recordings of one moment. The same recording is found by its timeline instead.
    private static func videoMoments(_ items: [Item], sensitivity: SimilaritySensitivity) throws -> [Link] {
        let prints = items.map { $0.feature.frames.map(\.unitPrint) }
        let byDuration = items.indices.sorted {
            (items[$0].feature.duration ?? 0) < (items[$1].feature.duration ?? 0)
        }
        var links: [Link] = []
        for position in byDuration.indices {
            try Task.checkCancellation()
            let first = byDuration[position]
            let duration = items[first].feature.duration ?? 0
            for second in byDuration[(position + 1)...] {
                guard (items[second].feature.duration ?? 0) - duration <= max(0.5, duration * 0.03) else { break }
                guard let gap = items[first].time.gap(to: items[second].time), gap <= 300 else { continue }
                let distances = zip(prints[first], prints[second]).map { a, b -> Float in
                    max(0, 2 - 2 * vDSP.dot(a, b)).squareRoot()
                }
                if distances.reduce(0, +) / Float(max(distances.count, 1)) <= sensitivity.limits.sameMoment {
                    links.append(Link(first: min(first, second), second: max(first, second), kind: .sameMoment))
                }
            }
        }
        return links
    }

    // MARK: - Shared footage

    private struct Pair: Hashable {
        let first: Int
        let second: Int
    }

    /// Alignments of every pair that shares footage, stored in both directions.
    private static func sharedFootage(_ items: [Item]) async throws -> [Pair: VideoAlignment] {
        let timelines = items.map { $0.feature.timeline.map(TimelineVectors.init) }
        let pairs = try footageCandidates(timelines)
        let workers = min(max(ProcessInfo.processInfo.activeProcessorCount / 2, 1), 8)
        var found: [Pair: VideoAlignment] = [:]
        try await withThrowingTaskGroup(of: [(Pair, VideoAlignment)].self) { group in
            for worker in 0..<workers {
                group.addTask(priority: .utility) {
                    try stride(from: worker, to: pairs.count, by: workers).compactMap { index in
                        try Task.checkCancellation()
                        let pair = pairs[index]
                        guard let first = timelines[pair.first], let second = timelines[pair.second] else { return nil }
                        return VideoAlignment.find(first, second).map { (pair, $0) }
                    }
                }
            }
            for try await part in group { for (pair, alignment) in part { found[pair] = alignment } }
        }

        let byDuration = items.indices.sorted {
            (items[$0].feature.duration ?? 0) < (items[$1].feature.duration ?? 0)
        }
        for position in byDuration.indices {
            try Task.checkCancellation()
            for other in byDuration[(position + 1)...] {
                let first = min(byDuration[position], other), second = max(byDuration[position], other)
                let gap = (items[other].feature.duration ?? 0) - (items[byDuration[position]].feature.duration ?? 0)
                guard gap <= 0.5 else { break }
                let pair = Pair(first: first, second: second)
                if found[pair] == nil { found[pair] = stillFootage(items[first], items[second]) }
            }
        }
        for (pair, alignment) in found { found[Pair(first: pair.second, second: pair.first)] = alignment.swapped }
        return found
    }

    /// Too short or motionless to compare changes over time: only a whole copy from the same
    /// moment, with equal pixels throughout, counts.
    private static func stillFootage(_ a: Item, _ b: Item) -> VideoAlignment? {
        guard let first = a.feature.duration, let second = b.feature.duration,
              abs(first - second) <= 0.5, hasSameShape(a, b), !a.time.isDifferentShot(from: b.time)
        else { return nil }
        let pairs = Array(zip(a.feature.frames, b.feature.frames))
        guard pairs.count(where: { $0.hasSamePixels(as: $1) == true }) >= 2,
              !pairs.contains(where: { $0.hasSamePixels(as: $1) == false })
        else { return nil }
        return VideoAlignment(
            firstCoversSecond: true, secondCoversFirst: true, isSamePicture: true, sharedDuration: min(first, second)
        )
    }

    /// Looks up a few moments of each video among all moments of all videos.
    private static func footageCandidates(_ timelines: [TimelineVectors?]) throws -> [Pair] {
        let width = TimelineVectors.width
        let changes = timelines.map { $0?.changes() }
        var probes: [Float] = [], probeOwners: [Int] = [], probeCounts = [Int](repeating: 0, count: timelines.count)
        for (index, change) in changes.enumerated() {
            guard let change else { continue }
            let moving = change.strengths.indices.filter { change.strengths[$0] > 0 }
            let count = min(moving.count, max(8, min(24, moving.count / 5)))
            for slot in 0..<count {
                // The liveliest moment of each part of the video is the most telling.
                let part = moving[slot * moving.count / count..<(slot + 1) * moving.count / count]
                let row = part.max { change.strengths[$0] < change.strengths[$1] }!
                probes += change.rows[row * width..<(row + 1) * width]
                probeOwners.append(index)
            }
            probeCounts[index] = count
        }
        guard !probeOwners.isEmpty else { return [] }
        let blockSize = 256
        let blocks = stride(from: 0, to: probeOwners.count, by: blockSize).map { start -> (Int, Int, [Float]) in
            let rows = min(blockSize, probeOwners.count - start)
            return (start, rows, Array(probes[start * width..<(start + rows) * width]))
        }
        var pairs = Set<Pair>()
        for (index, change) in changes.enumerated() {
            guard let change, probeCounts[index] > 0 else { continue }
            try Task.checkCancellation()
            let count = change.strengths.count
            var transposed = [Float](repeating: 0, count: change.rows.count)
            vDSP_mtrans(change.rows, 1, &transposed, 1, vDSP_Length(width), vDSP_Length(count))
            var hits: [Int: Int] = [:]
            var dots = [Float](repeating: 0, count: blockSize * count)
            for (start, rows, block) in blocks {
                vDSP_mmul(block, 1, transposed, 1, &dots, 1, vDSP_Length(rows), vDSP_Length(count), vDSP_Length(width))
                for row in 0..<rows where probeOwners[start + row] != index {
                    if vDSP.maximum(dots[row * count..<(row + 1) * count]) >= 0.6 {
                        hits[probeOwners[start + row], default: 0] += 1
                    }
                }
            }
            // A shorter version has nearly all of its moments in the longer one.
            for (owner, count) in hits where count * 2 >= probeCounts[owner] {
                pairs.insert(Pair(first: min(owner, index), second: max(owner, index)))
            }
        }
        return pairs.sorted { ($0.first, $0.second) < ($1.first, $1.second) }
    }

    /// One group per recording: every member shares footage with the longest version.
    private static func videoGroups(_ items: [Item], sensitivity: SimilaritySensitivity) async throws -> [SimilarMediaGroup] {
        let footage = try await sharedFootage(items)
        let neighbors = Dictionary(grouping: footage.keys, by: \.first).mapValues { $0.map(\.second) }
        let longestFirst = items.indices.sorted {
            (-(items[$0].feature.duration ?? 0), $0) < (-(items[$1].feature.duration ?? 0), $1)
        }
        var used = Set<Int>(), lesser = Set<Int>()
        var output: [SimilarMediaGroup] = []
        for leader in longestFirst where !used.contains(leader) {
            let others = (neighbors[leader] ?? []).filter { !used.contains($0) }
            guard !others.isEmpty else { continue }
            let members = ([leader] + others).sorted()
            used.formUnion(members)

            func advice(keeping kept: Int) -> [Int: KeepAdvice] {
                members.reduce(into: [:]) { result, index in
                    result[index] = index == kept ? .keep : VideoKeeper.advice(
                        for: items[index].candidate, keeping: items[kept].candidate,
                        alignment: footage[Pair(first: kept, second: index)]
                    )
                }
            }
            let choice = bestChoice(members, advice: advice)
            let ordered = [choice.index] + members.filter { $0 != choice.index }
            lesser.formUnion(ordered.dropFirst())
            let isWhole = others.allSatisfy {
                let alignment = footage[Pair(first: leader, second: $0)]!
                return alignment.isSamePicture && alignment.firstCoversSecond && alignment.secondCoversFirst
            }
            let kind = isWhole ? SimilarMediaKind.sameContent : .sameFootage
            output.append(SimilarMediaGroup(
                id: "S-\(kind.rawValue)-\(items[leader].member.assetID)",
                kind: kind,
                mediaKind: .video,
                members: ordered.map { index in
                    var member = items[index].member
                    member.isBestQuality = index == members[0]
                    member.advice = choice.advice[index]
                    return member
                }
            ))
        }
        let remaining = items.indices.filter { !lesser.contains($0) }.map { items[$0] }
        return output + groups(remaining, .video, links: try videoMoments(remaining, sensitivity: sensitivity))
    }

    // MARK: - Grouping

    /// The member that makes the most others redundant. Members come in order of quality, so
    /// the best of equals wins. Nothing is marked to keep when nothing would be redundant.
    private static func bestChoice(
        _ members: [Int], advice: (Int) -> [Int: KeepAdvice]
    ) -> (index: Int, advice: [Int: KeepAdvice]) {
        let choices = members.map { (index: $0, advice: advice($0)) }
        let counts = choices.map { $0.advice.values.count { $0 == .redundant } }
        let most = counts.max() ?? 0
        var choice = choices[counts.firstIndex(of: most) ?? 0]
        if most == 0 { choice.advice[choice.index] = nil }
        return choice
    }

    private static func photoAdvice(_ items: [Item], _ members: [Int], keeping kept: Int) -> [Int: KeepAdvice] {
        members.reduce(into: [:]) { result, index in
            if index == kept { return result[index] = .keep }
            switch items[index].feature.frames[0].hasNoVisibleDifference(from: items[kept].feature.frames[0]) {
            case true?: result[index] = items[index].photo.advice(keeping: items[kept].photo)
            case false?: result[index] = .isEdited
            case nil: break
            }
        }
    }

    /// Every member must match the group's best item directly. Following links from member
    /// to member would chain unrelated pictures into one group.
    private static func groups(_ items: [Item], _ mediaKind: MediaKind, links: [Link]) -> [SimilarMediaGroup] {
        var output: [SimilarMediaGroup] = []
        var redundant = Set<Int>()
        for kind in [SimilarMediaKind.sameContent, .sameMoment] {
            var neighbors: [Int: Set<Int>] = [:]
            for link in links where link.kind == kind {
                neighbors[link.first, default: []].insert(link.second)
                neighbors[link.second, default: []].insert(link.first)
            }
            var used = redundant
            for leader in items.indices where !used.contains(leader) {
                let members = (neighbors[leader] ?? []).subtracting(used).subtracting([leader]).sorted()
                guard !members.isEmpty else { continue }
                used.formUnion(members)
                used.insert(leader)
                // The best version still takes part in moment groups; its lesser copies do not.
                if kind == .sameContent { redundant.formUnion(members) }
                var all = [leader] + members
                var advice: [Int: KeepAdvice] = [:]
                if kind == .sameContent, mediaKind == .image {
                    let choice = bestChoice(all) { photoAdvice(items, all, keeping: $0) }
                    advice = choice.advice
                    all = [choice.index] + all.filter { $0 != choice.index }
                }
                output.append(SimilarMediaGroup(
                    id: "S-\(kind.rawValue)-\(items[leader].member.assetID)",
                    kind: kind,
                    mediaKind: mediaKind,
                    members: all.map { index in
                        var member = items[index].member
                        member.isBestQuality = index == leader
                        member.advice = advice[index]
                        return member
                    }
                ))
            }
        }
        return output
    }
}
