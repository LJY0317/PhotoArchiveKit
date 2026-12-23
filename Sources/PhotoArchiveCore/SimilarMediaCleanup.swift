import Foundation

public enum SimilarMediaCleanupError: LocalizedError {
    case sessionMismatch
    case nothingSelected
    case noItemWouldRemain
    case unknownItem(String)
    case protectedItem(String)

    public var errorDescription: String? {
        switch self {
        case .sessionMismatch: return "The selection no longer matches the current scan. Scan again first."
        case .nothingSelected: return "Nothing is selected."
        case .noItemWouldRemain: return "At least one item in every similar group must stay."
        case let .unknownItem(id): return "A selected item is not in the similar results: \(id)"
        case let .protectedItem(id): return "Every copy of a selected item is in an archive or read-only folder: \(id)"
        }
    }
}

/// Moves items a person picked among similar media. Similarity alone never selects anything:
/// the caller passes explicit item IDs, and whole items move together, so a Live Photo
/// cannot lose one half. Copies in archive and read-only folders always stay.
public enum SimilarMediaCleanupExecutor {
    public static func canMove(_ member: SimilarMediaMember, in report: ScanReport) -> Bool {
        !movableResources(member, roots: rootsByID(report)).isEmpty
    }

    public static func preflight(
        report: ScanReport,
        similar: SimilarMediaReport,
        selectedAssetIDs: Set<String>,
        destination: DuplicateCleanupDestination,
        catalogURL: URL = PhotoArchivePaths.defaultCatalogURL
    ) throws -> DuplicateReviewCleanupReport {
        try DuplicateReviewCleanupExecutor.validateDestination(destination, report: report)
        let verification = try verify(report, similar, selectedAssetIDs, catalogURL)
        let metadata = DuplicateReviewCleanupExecutor.destinationMetadata(destination)
        return DuplicateReviewCleanupExecutor.makeReport(
            report: report, verification: verification, dryRun: true,
            destinationKind: metadata.kind, targetPath: metadata.path,
            removedEmptyDirectoryCount: 0, filesModified: false, manifestPath: nil
        )
    }

    public static func apply(
        report: ScanReport,
        similar: SimilarMediaReport,
        selectedAssetIDs: Set<String>,
        destination: DuplicateCleanupDestination,
        catalogURL: URL = PhotoArchivePaths.defaultCatalogURL
    ) throws -> DuplicateReviewCleanupReport {
        try apply(
            report: report, similar: similar, selectedAssetIDs: selectedAssetIDs,
            destination: destination, catalogURL: catalogURL,
            trashMover: DuplicateReviewCleanupExecutor.systemTrashMover
        )
    }

    package static func apply(
        report: ScanReport,
        similar: SimilarMediaReport,
        selectedAssetIDs: Set<String>,
        destination: DuplicateCleanupDestination,
        catalogURL: URL,
        trashMover: (URL) throws -> URL
    ) throws -> DuplicateReviewCleanupReport {
        let lock = try PhotoArchiveOperationLock.acquire(catalogURL: catalogURL)
        defer { lock.release() }
        try DuplicateReviewCleanupExecutor.validateDestination(destination, report: report)
        let verification = try verify(report, similar, selectedAssetIDs, catalogURL)
        switch destination {
        case .systemTrash:
            return try DuplicateReviewCleanupExecutor.applySystemTrash(
                report: report, verification: verification, trashMover: trashMover
            )
        case let .customQuarantine(targetURL):
            return try DuplicateReviewCleanupExecutor.applyCustomQuarantine(
                report: report, policy: "similar_media_manual_selection_v1",
                verification: verification, targetURL: targetURL
            )
        }
    }

    private static func verify(
        _ report: ScanReport,
        _ similar: SimilarMediaReport,
        _ selected: Set<String>,
        _ catalogURL: URL
    ) throws -> DuplicateReviewCleanupExecutor.Verification {
        guard report.sessionID == similar.sessionID else { throw SimilarMediaCleanupError.sessionMismatch }
        guard !selected.isEmpty else { throw SimilarMediaCleanupError.nothingSelected }
        for group in similar.groups where group.members.allSatisfy({ selected.contains($0.assetID) }) {
            throw SimilarMediaCleanupError.noItemWouldRemain
        }
        let members = Dictionary(
            similar.groups.flatMap(\.members).map { ($0.assetID, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let roots = rootsByID(report)
        var chosen: [(assetID: String, resources: [ScannedResourceReport])] = []
        for assetID in selected.sorted() {
            guard let member = members[assetID] else { throw SimilarMediaCleanupError.unknownItem(assetID) }
            let resources = movableResources(member, roots: roots)
            guard !resources.isEmpty else { throw SimilarMediaCleanupError.protectedItem(assetID) }
            chosen.append((assetID, resources))
        }

        let details = try ArchiveScanner(catalogURL: catalogURL).duplicateReviewResourceDetails(
            resourceIDs: chosen.flatMap { $0.resources.map(\.resourceID) }
        )
        var hashes: [String: Data] = [:]
        var verifiedRoots = Set<String>()
        var moves: [DuplicateReviewCleanupExecutor.VerifiedMove] = []
        for (assetID, resources) in chosen {
            for resource in resources {
                let root = roots[resource.rootID]!
                if verifiedRoots.insert(root.rootID).inserted {
                    try DuplicateReviewCleanupExecutor.validateRootIdentity(root)
                }
                let rootURL = URL(fileURLWithPath: root.canonicalPath, isDirectory: true)
                    .resolvingSymlinksInPath().standardizedFileURL
                let url = try QuarantineExecutor.safeResourceURL(
                    rootURL: rootURL, relativePath: resource.relativePath
                )
                try QuarantineExecutor.validateCurrentFile(
                    url: url, expectedSize: resource.byteSize, rootURL: rootURL
                )
                _ = try DuplicateReviewCleanupExecutor.currentHash(
                    resource: resource, url: url, details: details[resource.resourceID],
                    expectedSessionID: report.sessionID, cache: &hashes
                )
                moves.append(.init(
                    itemID: assetID, resourceID: resource.resourceID, rootID: resource.rootID,
                    role: resource.role, relativePath: resource.relativePath, sourceURL: url,
                    byteSize: resource.byteSize, isRedundant: false
                ))
            }
        }
        return .init(
            moves: moves, itemCount: chosen.count, nonRedundantResourceCount: moves.count,
            removeAllItemCount: 0, onlyCompleteLivePhotoPairRemovalCount: 0
        )
    }

    private static func rootsByID(_ report: ScanReport) -> [String: RootScanReport] {
        Dictionary(uniqueKeysWithValues: report.roots.map { ($0.rootID, $0) })
    }

    private static func movableResources(
        _ member: SimilarMediaMember,
        roots: [String: RootScanReport]
    ) -> [ScannedResourceReport] {
        member.resources.filter { roots[$0.rootID]?.usageRole.userPurpose == .standard }
    }
}
