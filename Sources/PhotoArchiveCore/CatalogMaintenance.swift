import Foundation

/// Keeps the catalog in proportion to the files that exist. Runs only at the end of a scan,
/// and only for folders that were just read completely.
extension SQLiteCatalog {
    static let missingRecordLifetime: TimeInterval = 90 * 86400

    /// Comparison results of missing files go at once, because they can be made again.
    /// Records of missing files go after 90 days, except those with a content hash:
    /// restoring a quarantined file is verified against it.
    func removeRecordsOfMissingFiles(sessionID: String, rootIDs: [String], now: Date) throws {
        try withTransaction {
            for rootID in rootIDs {
                try run(
                    """
                    DELETE FROM similarity_features WHERE resource_id IN (
                        SELECT id FROM resources WHERE root_id = ? AND last_seen_session <> ?
                    )
                    """,
                    bindings: [.text(rootID), .text(sessionID)]
                )
                try execute("CREATE TEMP TABLE IF NOT EXISTS expired (resource_id TEXT PRIMARY KEY, asset_id TEXT)")
                try execute("DELETE FROM expired")
                try run(
                    """
                    INSERT OR IGNORE INTO expired
                    SELECT r.id, ar.asset_id FROM resources r
                    JOIN scan_sessions s ON s.id = r.last_seen_session
                    LEFT JOIN asset_resources ar ON ar.resource_id = r.id
                    WHERE r.root_id = ? AND r.exact_hash IS NULL AND r.last_seen_session <> ?
                      AND COALESCE(s.completed_at, s.started_at) < ?
                    """,
                    bindings: [
                        .text(rootID), .text(sessionID),
                        .double(now.timeIntervalSince1970 - Self.missingRecordLifetime)
                    ]
                )
                try execute(
                    """
                    DELETE FROM resources WHERE id IN (SELECT resource_id FROM expired);
                    DELETE FROM logical_assets WHERE id IN (SELECT asset_id FROM expired)
                        AND NOT EXISTS (SELECT 1 FROM asset_resources ar WHERE ar.asset_id = logical_assets.id);
                    """
                )
            }
        }
    }

    /// Returns space to the disk once a good part of the file is unused.
    func compactIfWorthwhile() throws {
        func number(_ sql: String) throws -> Int { Int(try queryText(sql, bindings: []) ?? "") ?? 0 }
        let free = try number("PRAGMA freelist_count"), total = try number("PRAGMA page_count")
        guard free * 4 >= total, free * (try number("PRAGMA page_size")) >= 16 << 20 else { return }
        try execute("VACUUM")
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }

    func similarityCacheSize() throws -> Int64 {
        Int64(try queryText("SELECT COALESCE(SUM(LENGTH(payload)), 0) FROM similarity_features", bindings: []) ?? "") ?? 0
    }

    func clearSimilarityCache() throws {
        try execute("DELETE FROM similarity_features")
        try compactIfWorthwhile()
    }
}

/// The stored results of comparing photos and videos. Clearing them only means that the
/// next comparison reads every file again.
public enum SimilarityCache {
    public static func size(catalogURL: URL = PhotoArchivePaths.defaultCatalogURL) throws -> Int64 {
        guard FileManager.default.fileExists(atPath: catalogURL.path) else { return 0 }
        return try SQLiteCatalog(url: catalogURL).similarityCacheSize()
    }

    public static func clear(catalogURL: URL = PhotoArchivePaths.defaultCatalogURL) throws {
        let lock = try PhotoArchiveOperationLock.acquire(catalogURL: catalogURL)
        defer { lock.release() }
        try SQLiteCatalog(url: catalogURL).clearSimilarityCache()
    }
}
