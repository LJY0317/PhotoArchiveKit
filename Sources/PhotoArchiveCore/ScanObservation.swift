import CryptoKit
import Foundation

/// Bounded aggregate evidence, never a snapshot or authorization to mutate media.
public struct ScanObservation: Codable, Sendable, Equatable {
    public let summary: ScanSummary
    public let durationMilliseconds: Int
    public let phaseMilliseconds: [String: Int]
    public let warningCounts: [String: Int]
    public let interruptedScansRecovered: Bool
    public let metadataCacheEnabled: Bool
    public let hashCacheEnabled: Bool
    public let exactDuplicatesComputed: Bool
    public let archiveIntegrityComputed: Bool
    public let exactEngine: ExactDuplicateEngine

    init(report: ScanReport, options: ScanOptions, duration: Int, phases: [String: Int]) {
        summary = report.summary
        durationMilliseconds = duration
        phaseMilliseconds = phases
        // Never persist arbitrary warning text, paths, identifiers or unrecognized codes.
        warningCounts = Self.countWarnings(report.warnings)
        interruptedScansRecovered = report.notices.contains { $0.code == "interrupted_scan_sessions_recovered" }
        metadataCacheEnabled = options.reuseMetadataCache
        hashCacheEnabled = options.reuseExactHashCache
        exactDuplicatesComputed = options.computeExactDuplicates
        archiveIntegrityComputed = options.computeArchiveIntegrityPreconditions
        exactEngine = options.exactDuplicateEngine
    }

    private static let warningCodes = Set([
            "enumeration_error", "resource_values_error", "archive_inventory_cache_invalid",
            "exact_hash_error", "metadata_probe_failed", "filename_collision", "unverified_basename_pair",
            "live_photo_occurrence_still_only", "live_photo_occurrence_video_only",
            "live_photo_occurrence_multiple_stills", "live_photo_occurrence_multiple_videos",
            "live_photo_occurrence_multiple_variants", "live_photo_occurrence_still_image_time_missing",
            "live_photo_occurrence_still_image_time_invalid", "live_photo_occurrence_still_image_time_unreadable"
        ])

    public static func countWarnings(_ warnings: [ScanWarning]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for warning in warnings {
            counts[warningCodes.contains(warning.code) ? warning.code : "other", default: 0] += 1
        }
        return counts
    }

    // Even a malformed local observation must not smuggle strings into agent output.
    var hasSafeAggregateKeys: Bool {
        let phases: Set<String> = ["enumerating", "metadata", "hashing_duplicates", "hashing_integrity", "cataloging"]
        return Set(phaseMilliseconds.keys).isSubset(of: phases)
            && Set(warningCounts.keys).isSubset(of: Self.warningCodes.union(["other"]))
            && phaseMilliseconds.values.allSatisfy { $0 >= 0 }
            && warningCounts.values.allSatisfy { $0 >= 0 }
            && durationMilliseconds >= 0
            && [summary.resourceCount, summary.reusedMetadataCount, summary.reusedExactHashCount]
                .allSatisfy { $0 >= 0 }
    }

    // Local-only scope key: never returned by diagnostic queries. Include workload settings
    // and relevant environment, so fresh scans and different root sets are not compared.
    static func scopeKey(roots: [RootDescriptor], options: ScanOptions) -> Data {
        let parts = roots.map {
            [$0.id, $0.kind.rawValue, $0.usageRole.rawValue, $0.provenance.rawValue].joined(separator: ":")
        }.sorted() + [
            "observation-v1", ProcessInfo.processInfo.operatingSystemVersionString,
            String(MetadataProbe.cacheVersion), String(options.computeExactDuplicates),
            String(options.computeArchiveIntegrityPreconditions), String(options.reuseMetadataCache),
            String(options.reuseExactHashCache), options.exactDuplicateEngine.rawValue,
            String(options.eventGap), String(options.maxConcurrentProbes)
        ]
        return Data(SHA256.hash(data: Data(parts.joined(separator: "|").utf8)))
    }
}

/// A change in comparable scan settings, not proof that the underlying media stayed unchanged.
public struct ScanObservationDelta: Codable, Sendable, Equatable {
    public let resourceCount: Int
    public let durationMilliseconds: Int
    public let reusedMetadataCount: Int
    public let reusedExactHashCount: Int
    public let warningCounts: [String: Int]

    init(latest: ScanObservation, previous: ScanObservation) {
        resourceCount = latest.summary.resourceCount - previous.summary.resourceCount
        durationMilliseconds = latest.durationMilliseconds - previous.durationMilliseconds
        reusedMetadataCount = latest.summary.reusedMetadataCount - previous.summary.reusedMetadataCount
        reusedExactHashCount = latest.summary.reusedExactHashCount - previous.summary.reusedExactHashCount
        var counts: [String: Int] = [:]
        for code in Set(latest.warningCounts.keys).union(previous.warningCounts.keys) {
            let delta = (latest.warningCounts[code] ?? 0) - (previous.warningCounts[code] ?? 0)
            if delta != 0 { counts[code] = delta }
        }
        warningCounts = counts
    }
}

public struct ScanImprovementCandidate: Codable, Sendable, Equatable {
    public let code: String
    public let affectedCount: Int
    public let alsoObservedInPreviousComparableScan: Bool
}

public struct ScanDiagnostics: Codable, Sendable, Equatable {
    public let catalogState: String
    public let latest: ScanObservation?
    public let previousComparable: ScanObservation?
    public let delta: ScanObservationDelta?
    public let candidates: [ScanImprovementCandidate]
    public let latestRecordedSessionStatus: String?

    init(catalogState: String, latest: ScanObservation? = nil, previousComparable: ScanObservation? = nil,
         latestRecordedSessionStatus: String? = nil) {
        self.catalogState = catalogState
        self.latest = latest
        self.previousComparable = previousComparable
        if let latest, let previousComparable {
            delta = ScanObservationDelta(latest: latest, previous: previousComparable)
        } else {
            delta = nil
        }
        self.latestRecordedSessionStatus = latestRecordedSessionStatus
        // Actionable failures only. A missing counterpart or filename collision is not
        // a software defect, and timing/cache changes alone do not prove a regression.
        let actionable = ["enumeration_error", "resource_values_error", "archive_inventory_cache_invalid",
                          "exact_hash_error", "metadata_probe_failed",
                          "live_photo_occurrence_still_image_time_unreadable", "other"]
        var candidates: [ScanImprovementCandidate] = []
        if let latest {
            for code in actionable {
                guard let count = latest.warningCounts[code], count > 0 else { continue }
                candidates.append(ScanImprovementCandidate(
                    code: code, affectedCount: count,
                    alsoObservedInPreviousComparableScan: (previousComparable?.warningCounts[code] ?? 0) > 0
                ))
            }
            if latest.interruptedScansRecovered {
                candidates.append(ScanImprovementCandidate(
                    code: "interrupted_scan_sessions_recovered", affectedCount: 1,
                    alsoObservedInPreviousComparableScan: previousComparable?.interruptedScansRecovered ?? false
                ))
            }
        }
        if latestRecordedSessionStatus == "failed" || latestRecordedSessionStatus == "interrupted" {
            candidates.append(ScanImprovementCandidate(
                code: "latest_scan_not_completed", affectedCount: 1,
                alsoObservedInPreviousComparableScan: false
            ))
        }
        self.candidates = candidates
    }

    /// Inspect aggregate scan evidence and the recorded session status only.
    /// Never create or migrate a catalog, enumerate media, or validate apply authority.
    public static func inspect(catalogURL: URL = PhotoArchivePaths.defaultCatalogURL) -> ScanDiagnostics {
        guard FileManager.default.fileExists(atPath: catalogURL.path) else {
            return ScanDiagnostics(catalogState: "missing")
        }
        do {
            let catalog = try SQLiteCatalog(url: catalogURL, readOnly: true)
            return try catalog.scanDiagnostics()
        } catch {
            return ScanDiagnostics(catalogState: "unavailable")
        }
    }
}
