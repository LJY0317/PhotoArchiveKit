import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import PhotoArchiveCore

/// File formats, silent-change detection, Takeout naming and similar media.
enum MediaAwarenessChecks {
    static func run(temporary: URL) async throws {
        try await checkFormats(in: folder("formats", temporary))
        try await checkSilentChanges(in: folder("integrity", temporary))
        try await checkTakeoutNames(in: folder("takeout", temporary))
        try await checkDatedCopyStays(in: folder("dated-copy", temporary))
        try checkPhotoAdvice()
        try await checkCaptionedPhotos(in: folder("captioned-photos", temporary))
        try await checkSimilarPhotos(in: folder("similar-photos", temporary))
        try await checkSimilarVideos(in: folder("similar-videos", temporary))
        try await checkVideoVersions(in: folder("video-versions", temporary))
        try await checkSimilarCleanup(in: folder("similar-cleanup", temporary))
        try await checkMissingFileRecords(in: folder("missing-records", temporary))
        try await checkOverlappingCatalogUse(in: folder("overlap", temporary))
    }

    // MARK: - Formats

    private static func checkFormats(in base: URL) async throws {
        let root = try folder("root", base)
        let images = ["heic", "JPG", "png", "gif", "webp", "avif", "jxl", "bmp", "cr2", "CR3", "nef", "arw", "raf", "dng"]
        let videos = ["mov", "mp4", "m4v", "3gp", "avi", "mkv", "mts", "m2ts", "mpg", "wmv", "webm"]
        for (index, ext) in (images + videos + ["pdf", "svg", "ts", "zip", "zip"]).enumerated() {
            try Data("synthetic-\(index)".utf8).write(to: root.appendingPathComponent("f\(index).\(ext)"))
        }
        try Data("x".utf8).write(to: folder("Mine.photoslibrary", root).appendingPathComponent("inside.jpg"))
        let catalog = base.appendingPathComponent("c.sqlite3")
        _ = try RootRegistry.addComparisonRoot(url: root, purpose: .standard, catalogURL: catalog)
        let scanner = try ArchiveScanner(catalogURL: catalog)
        let report = try await scanner.scan(roots: [ScanRoot(url: root, kind: .inbox)])
        try expect(report.resources.count { $0.mediaKind == .image } == images.count, "every listed image format is media")
        try expect(report.resources.count { $0.mediaKind == .video } == videos.count, "every listed video format is media")
        try expect(
            report.roots[0].excludedFileCounts == ["pdf": 1, "svg": 1, "ts": 1, "zip": 2],
            "files left out must be reported by extension"
        )
        try expect(report.warnings.contains { $0.code == "photo_library_skipped" }, "a skipped photo library must be reported")
        let agent = String(decoding: try JSONEncoder().encode(AgentSafeScanReport(report: report)), as: UTF8.self)
        try expect(agent.contains("\"excludedFileCount\":5") && !agent.contains("zip"), "agent output has only the count")
        let reloaded = try scanner.latestReusableDuplicateReviewScanReport()
        try expect(reloaded?.roots.first?.excludedFileCount == 5, "excluded files survive a reload from the catalog")
    }

    // MARK: - Silent changes

    private static func checkSilentChanges(in base: URL) async throws {
        let root = try folder("root", base)
        _ = try RootMarkerStore.create(at: root)
        let catalog = base.appendingPathComponent("c.sqlite3")
        let file = root.appendingPathComponent("a.jpg")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let original = Data("trusted-original-bytes".utf8)
        func write(_ data: Data, date: Date) throws {
            try data.write(to: file)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        func index(apply: Bool = false, accept: Bool = false) async throws -> ArchiveRootInventoryReport {
            try await ArchiveRootIndexer.run(
                rootURL: root, catalogURL: catalog, writeSnapshot: apply, acceptChanges: accept, reuseHashCache: false
            )
        }

        try write(original, date: date)
        try expect(try await index(apply: true).integrityFindingCount == 0, "a first index has nothing to compare")

        var damaged = original
        damaged[3] ^= 1
        try write(damaged, date: date)
        try expect(try await index().integrityFindingCount == 1, "a flipped bit with an unchanged date must be found")
        try expect(try await index().integrityFindingCount == 1, "the finding must survive another scan")
        do {
            _ = try await index(apply: true)
            throw SelfTestFailure("the inventory was rewritten over damaged content")
        } catch ArchiveRootInventoryError.unresolvedIntegrityFindings(1) {}

        try write(original, date: date)
        try expect(try await index(apply: true).integrityFindingCount == 0, "restored content must clear the finding")

        try write(damaged, date: date.addingTimeInterval(60))
        try expect(try await index().integrityFindingCount == 0, "an edit with a new date is not damage")

        try write(original, date: date.addingTimeInterval(60))
        try expect(try await index().integrityFindingCount == 1, "damage after an edit must be found")
        try expect(try await index(accept: true).integrityFindingCount == 0, "accepted content becomes trusted")
        try expect(try await index().integrityFindingCount == 0, "accepted content stays trusted")

        // A Mac that has never seen the drive still has the inventory stored on it.
        _ = try await index(apply: true)
        try write(damaged, date: date.addingTimeInterval(60))
        let other = try await ArchiveRootIndexer.run(
            rootURL: root, catalogURL: base.appendingPathComponent("other.sqlite3"), reuseHashCache: false
        )
        try expect(other.integrityFindingCount == 1, "the inventory on the drive must expose damage on another Mac")
    }

    // MARK: - Takeout

    private static func checkTakeoutNames(in base: URL) async throws {
        let root = try folder("root", base)
        let longName = "a-very-long-synthetic-photo-name-that-takeout-cuts-short"
        // media, sidecar, title, timestamp expected for the media
        let pairs: [(media: String, sidecar: String?, title: String, time: Int)] = [
            ("IMG_1.png", "IMG_1.png.json", "IMG_1.png", 1_500_000_001),
            ("IMG_1(1).png", "IMG_1.png(1).json", "IMG_1.png", 1_500_000_002),
            ("IMG_2.png", "IMG_2.png.supplemental-metadata.json", "IMG_2.png", 1_500_000_003),
            ("IMG_2(1).png", "IMG_2.png.supplemental-metadata(1).json", "IMG_2.png", 1_500_000_004),
            ("IMG_3.png", "IMG_3.png.supplemental-me.json", "IMG_3.png", 1_500_000_005),
            ("IMG_1-edited.png", nil, "", 1_500_000_001),
            ("IMG_2-수정됨.png", nil, "", 1_500_000_003),
            ("IMG_4 (1).png", "IMG_4 (1).png.json", "IMG_4 (1).png", 1_500_000_006),
            ("IMG_3.MP4", nil, "", 1_500_000_005),
            (String(longName.prefix(47)) + ".png", String(longName.prefix(46)) + ".json", longName + ".png", 1_500_000_007)
        ]
        for (index, pair) in pairs.enumerated() {
            try Data("takeout-\(index)".utf8).write(to: root.appendingPathComponent(pair.media))
            guard let sidecar = pair.sidecar else { continue }
            let json = ["title": pair.title, "photoTakenTime": ["timestamp": String(pair.time)]] as [String: Any]
            try JSONSerialization.data(withJSONObject: json).write(to: root.appendingPathComponent(sidecar))
        }
        try Data("no-sidecar".utf8).write(to: root.appendingPathComponent("IMG_9.png"))
        try Data("<x/>".utf8).write(to: root.appendingPathComponent("IMG_9.png.xmp"))

        let report = try await ArchiveScanner(catalogURL: base.appendingPathComponent("c.sqlite3")).scan(
            roots: [ScanRoot(url: root, kind: .importSource, provenance: .googleTakeout)]
        )
        for pair in pairs {
            let name = pair.media.decomposedStringWithCanonicalMapping
            let resource = report.resources.first {
                $0.fileName.decomposedStringWithCanonicalMapping == name
            }
            try expect(
                resource?.captureTime?.instant == Date(timeIntervalSince1970: Double(pair.time)),
                "Takeout date for \(pair.media) came from the wrong sidecar"
            )
        }
        try expect(
            report.resources.first { $0.fileName == "IMG_9.png" }?.captureTime?.source != .googleTakeoutPhotoTakenTime,
            "a file without a sidecar must not borrow another file's date"
        )
        try expect(report.roots[0].unrecognizedSidecars == 0, "every synthetic sidecar should be paired")
    }

    /// Of two identical files the dated one stays, even when the other was added first.
    private static func checkDatedCopyStays(in base: URL) async throws {
        let root = try folder("root", base)
        let undated = try folder("Album", root).appendingPathComponent("20181001_174119.3gp")
        let dated = try folder("Photos from 2018", root).appendingPathComponent("20181001_174119.3gp")
        try Data("identical".utf8).write(to: undated)
        try await Task.sleep(for: .milliseconds(1_100))
        try Data("identical".utf8).write(to: dated)
        let json = ["title": dated.lastPathComponent, "photoTakenTime": ["timestamp": "1538383279"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: json).write(to: dated.appendingPathExtension("json"))

        let report = try await ArchiveScanner(catalogURL: base.appendingPathComponent("c.sqlite3")).scan(
            roots: [ScanRoot(url: root, kind: .importSource, provenance: .googleTakeout)]
        )
        let item = ReconciliationPlanner.makePlan(from: report).items.first { $0.decision == .automaticRedundant }
        try expect(
            item?.preferredResources.map(\.relativePath) == ["Photos from 2018/20181001_174119.3gp"],
            "the copy with a capture date must be kept, got \(item?.preferredResources.map(\.relativePath) ?? []) from \(report.resources.map { ($0.relativePath, $0.captureTime?.confidence) })"
        )
    }

    // MARK: - Similar media

    private static func checkSimilarPhotos(in base: URL) async throws {
        let root = try folder("root", base)
        for seed in 1...8 {
            let time = "2024:05:0\(seed) 10:00:00"
            let scene = SyntheticScene(seed: UInt64(seed))
            let full = scene.image(width: 960, height: 720)
            try write(full, to: root.appendingPathComponent("s\(seed)-original.jpg"), time: time)
            try write(
                scene.image(width: 480, height: 360),
                to: root.appendingPathComponent("s\(seed)-small.jpg"), quality: 0.4, time: nil
            )
            try write(full, to: root.appendingPathComponent("s\(seed)-converted.heic"), type: "public.heic", time: time)
            // The next frame of a burst: everything moved a little, one second later.
            try write(
                scene.image(width: 960, height: 720, shift: 40),
                to: root.appendingPathComponent("s\(seed)-burst.jpg"), time: "2024:05:0\(seed) 10:00:01"
            )
        }
        let catalog = base.appendingPathComponent("c.sqlite3")
        let scan = try await ArchiveScanner(catalogURL: catalog).scan(roots: [ScanRoot(url: root, kind: .inbox)])
        let similar = try await SimilarMediaFinder.find(in: scan, catalogURL: catalog)

        try expect(similar.unreadableCount == 0, "synthetic photos must be readable")
        for group in similar.groups {
            let scenes = Set(group.members.map { $0.representative.fileName.prefix(2) })
            try expect(scenes.count == 1, "different scenes were grouped together")
        }
        let same = similar.groups.filter { $0.kind == .sameContent }
        try expect(same.count == 8, "each scene should have one same-content group, got \(same.count)")
        try expect(
            same.allSatisfy { group in
                Set(group.members.map { $0.representative.fileName.dropFirst(3) })
                    == ["original.jpg", "small.jpg", "converted.heic"]
            },
            "resized and converted copies belong together, burst frames do not"
        )
        try expect(
            same.allSatisfy { $0.members.first { $0.representative.fileName.contains("small") }?.isBestQuality == false },
            "a reduced copy must never be marked as the best quality"
        )
        try expect(
            same.allSatisfy { group in
                group.members.filter { $0.advice == .redundant }.map(\.representative.fileName).allSatisfy { $0.contains("small") }
                    && Set(group.members.map(\.advice)) == [.keep, .redundant, .isOtherFormat]
            },
            "only the reduced copy is redundant, got \(same.map { $0.members.map { ($0.representative.fileName, $0.advice) } })"
        )
        let moments = similar.groups.filter { $0.kind == .sameMoment }
        try expect(
            moments.allSatisfy { $0.recommendedAssetID == nil && $0.members.allSatisfy { $0.advice == nil } },
            "different shots must be left to a person"
        )
        try expect(moments.count == 8 && moments.allSatisfy { $0.members.count == 2 }, "burst frames form a moment group")

        let again = try await SimilarMediaFinder.find(in: scan, catalogURL: catalog)
        try expect(again.reusedCount == again.analyzedCount && again.groups == similar.groups, "features must be cached")
        let agent = String(decoding: try JSONEncoder().encode(AgentSafeSimilarMediaReport(report: again)), as: UTF8.self)
        try expect(!agent.contains("original") && !agent.contains(root.path), "agent output exposed a file name")
    }

    /// A caption may leave two photos in one group, but never makes either redundant.
    private static func checkCaptionedPhotos(in base: URL) async throws {
        let root = try folder("root", base)
        for seed in 1...8 {
            let scene = SyntheticScene(seed: UInt64(seed)), time = "2024:05:0\(seed) 10:00:00"
            try write(scene.image(width: 960, height: 720), to: root.appendingPathComponent("s\(seed)-plain.jpg"), time: time)
            try write(
                scene.image(width: 480, height: 360, hasCaption: true),
                to: root.appendingPathComponent("s\(seed)-caption.jpg"), time: time
            )
        }
        let catalog = base.appendingPathComponent("c.sqlite3")
        let scan = try await ArchiveScanner(catalogURL: catalog).scan(roots: [ScanRoot(url: root, kind: .inbox)])
        let members = try await SimilarMediaFinder.find(in: scan, catalogURL: catalog).groups.flatMap(\.members)
        try expect(
            members.contains { $0.advice == .isEdited } && !members.contains { $0.advice == .redundant },
            "a captioned photo must not be suggested, got \(members.map { ($0.representative.fileName, $0.advice) })"
        )
    }

    /// What each photo has that the one to keep would lose.
    private static func checkPhotoAdvice() throws {
        func photo(
            _ pixels: Int, _ bytes: Int64, _ type: UTType, live: Bool = false, date: Bool = true, camera: Bool = true
        ) -> PhotoCandidate {
            PhotoCandidate(pixelCount: pixels, byteSize: bytes, type: type, isLivePhoto: live, hasDate: date, hasCameraDate: camera)
        }
        let original = photo(100, 50, .heic)
        let cases: [(PhotoCandidate, KeepAdvice)] = [
            (photo(40, 90, .jpeg), .redundant),
            (photo(100, 90, .jpeg), .isOtherFormat),
            (photo(120, 40, .jpeg), .hasBetterPicture),
            (photo(100, 60, .heic), .hasBetterPicture),
            (photo(40, 20, .jpeg, live: true), .hasMotion),
            (photo(100, 90, .rawImage), .isOtherFormat)
        ]
        for (other, expected) in cases {
            let found = other.advice(keeping: original)
            try expect(found == expected, "photo advice should be \(expected), got \(found)")
        }
        let stripped = photo(200, 90, .jpeg, camera: false)
        try expect(photo(100, 50, .jpeg).advice(keeping: stripped) == .hasOriginalDetails, "camera details must not be lost")
    }

    private static func checkSimilarVideos(in base: URL) async throws {
        let root = try folder("root", base)
        for seed in 21...23 {
            let scene = SyntheticScene(seed: UInt64(seed))
            try await scene.writeMovie(to: root.appendingPathComponent("v\(seed)-large.mov"), width: 640, height: 480)
            try await scene.writeMovie(to: root.appendingPathComponent("v\(seed)-small.mp4"), width: 320, height: 240)
        }
        // HD without colour tags, read through ffmpeg on one side and AVFoundation on the other.
        let original = root.appendingPathComponent("v24-large.mov")
        try await SyntheticScene(seed: 24).writeMovie(to: original, width: 1280, height: 960)
        let converted = root.appendingPathComponent("v24-converted.mkv")
        let hasConverted = convertWithFFmpeg(original, to: converted)
        if !hasConverted { print("skipped: MKV comparison needs ffmpeg") }

        let catalog = base.appendingPathComponent("c.sqlite3")
        let scan = try await ArchiveScanner(catalogURL: catalog).scan(roots: [ScanRoot(url: root, kind: .inbox)])
        let similar = try await SimilarMediaFinder.find(in: scan, catalogURL: catalog)
        try expect(similar.groups.count == (hasConverted ? 4 : 3), "each re-encoded video should have one group, got \(similar.groups.count)")
        for group in similar.groups {
            try expect(
                group.kind == .sameContent && group.members.count == 2
                    && Set(group.members.map { $0.representative.fileName.prefix(3) }).count == 1,
                "a re-encoded video must be grouped with its own original"
            )
            try expect(
                !group.members[0].representative.fileName.contains("small"), "the larger video is the best quality"
            )
        }
    }

    /// Trimmed, captioned and re-encoded versions, and what may be suggested for removal.
    private static func checkVideoVersions(in base: URL) async throws {
        let root = try folder("root", base)
        func movie(
            _ name: String, seed: UInt64, height: Int = 720, frames: Range<Int> = 0..<80,
            hasCaption: Bool = false, passerby: Double? = nil
        ) async throws {
            try await SyntheticScene(seed: seed).writeMovie(
                to: root.appendingPathComponent(name), width: height * 4 / 3, height: height,
                frames: frames, pace: passerby == nil ? 6 : 0, hasCaption: hasCaption, passerby: passerby
            )
        }
        try await movie("a-full.mov", seed: 31)
        try await movie("a-small.mp4", seed: 31, height: 360)
        try await movie("a-start-cut.mov", seed: 31, frames: 23..<80)
        try await movie("a-middle.mov", seed: 31, frames: 22..<62)
        try await movie("a-caption.mov", seed: 31, hasCaption: true)
        // The longer one is worse, so neither can go without a loss.
        try await movie("b-full-small.mov", seed: 32, height: 360)
        try await movie("b-cut-large.mov", seed: 32, frames: 20..<70)
        // Each has scenes the other lacks.
        try await movie("c-first.mov", seed: 33, frames: 0..<60)
        try await movie("c-second.mov", seed: 33, frames: 20..<80)
        // Two takes from one tripod: the same view, but different events.
        try await movie("d-take1.mov", seed: 34, passerby: 1)
        try await movie("d-take2.mov", seed: 34, passerby: 2.7)

        let catalog = base.appendingPathComponent("c.sqlite3")
        let scan = try await ArchiveScanner(catalogURL: catalog).scan(roots: [ScanRoot(url: root, kind: .inbox)])
        let similar = try await SimilarMediaFinder.find(in: scan, catalogURL: catalog)
        let found = similar.groups.map { group in
            Dictionary(uniqueKeysWithValues: group.members.map { ($0.representative.fileName, $0.advice) })
        }
        let expected: [[String: KeepAdvice?]] = [
            ["a-full.mov": .keep, "a-small.mp4": .redundant, "a-start-cut.mov": .redundant,
             "a-middle.mov": .redundant, "a-caption.mov": .isEdited],
            ["b-cut-large.mov": nil, "b-full-small.mov": .hasOtherScenes],
            ["c-first.mov": nil, "c-second.mov": .hasOtherScenes]
        ]
        try expect(
            found.count == expected.count && expected.allSatisfy { found.contains($0) },
            "video versions should be grouped with safe advice, got \(found)"
        )
    }

    private static func checkSimilarCleanup(in base: URL) async throws {
        let main = try folder("main", base), archive = try folder("archive", base)
        let scene = SyntheticScene(seed: 5)
        let time = "2024:06:01 09:00:00"
        let still = main.appendingPathComponent("live.jpg"), motion = main.appendingPathComponent("live.mov")
        let id = "00000000-1111-4222-8333-444455556666" // The maker note field is exactly 36 characters.
        try write(scene.image(width: 480, height: 360), to: still, time: time, contentIdentifier: id)
        try await writeSyntheticTimedMetadataMovie(to: motion, markerValues: [0], contentIdentifier: id)
        let large = main.appendingPathComponent("large.jpg")
        try write(scene.image(width: 960, height: 720), to: large, time: time)
        try FileManager.default.copyItem(at: still, to: archive.appendingPathComponent("live.jpg"))
        try FileManager.default.copyItem(at: motion, to: archive.appendingPathComponent("live.mov"))
        let archivedOnly = archive.appendingPathComponent("tiny.jpg")
        try write(scene.image(width: 240, height: 180), to: archivedOnly, time: time)

        let catalog = base.appendingPathComponent("c.sqlite3")
        for (url, purpose) in [(main, RootUserPurpose.standard), (archive, RootUserPurpose.archive)] {
            _ = try RootRegistry.addComparisonRoot(url: url, purpose: purpose, catalogURL: catalog)
        }
        let scan = try await ArchiveScanner(catalogURL: catalog).scan(roots: try RootRegistry.list(catalogURL: catalog).map {
            ScanRoot(url: URL(fileURLWithPath: $0.canonicalPath), kind: $0.kind, provenance: $0.provenance)
        })
        let similar = try await SimilarMediaFinder.find(in: scan, catalogURL: catalog)
        guard let group = similar.groups.first, similar.groups.count == 1, group.members.count == 3,
              let live = group.members.first(where: \.isLivePhoto),
              let best = group.members.first(where: \.isBestQuality),
              let tiny = group.members.first(where: { $0.representative.fileName == "tiny.jpg" })
        else {
            let found = similar.groups.map { group in
                "\(group.kind.rawValue)[" + group.members.map {
                    "\($0.representative.fileName) live=\($0.isLivePhoto)"
                }.joined(separator: ", ") + "]"
            }
            throw SelfTestFailure("expected one group of a Live Photo and two stills, got \(found)")
        }
        try expect(live.resources.count == 4, "a Live Photo is one item with every copy of both halves")
        try expect(!SimilarMediaCleanupExecutor.canMove(tiny, in: scan), "an archived item cannot be moved")

        func apply(_ ids: Set<String>, mover: (URL) throws -> URL) throws -> DuplicateReviewCleanupReport {
            try SimilarMediaCleanupExecutor.apply(
                report: scan, similar: similar, selectedAssetIDs: ids,
                destination: .systemTrash, catalogURL: catalog, trashMover: mover
            )
        }
        func rejects(_ ids: Set<String>, _ message: String) throws {
            do {
                _ = try apply(ids) { _ in throw SelfTestFailure("a rejected cleanup tried to move a file") }
            } catch let error as SelfTestFailure { throw error } catch { return }
            throw SelfTestFailure(message)
        }
        try rejects(Set(group.members.map(\.assetID)), "a whole group must not be removable")
        try rejects([tiny.assetID], "an archived item must not be removable")

        // Changed after the scan: refuse instead of moving something the person never saw.
        let originalStill = try Data(contentsOf: still)
        var changed = originalStill
        changed[changed.count - 3] ^= 0x10
        try changed.write(to: still)
        try rejects([live.assetID], "a file changed after the scan must not be moved")
        try originalStill.write(to: still)

        let trash = try folder("trash", base)
        // A failure on the second half must bring the first half back.
        var calls = 0
        try? _ = apply([live.assetID]) { url in
            calls += 1
            if calls == 2 { throw SelfTestFailure("synthetic trash failure") }
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        try expect(calls == 2 && exists(still) && exists(motion), "a failed cleanup must restore both Live Photo halves")

        let result = try apply([live.assetID]) { url in
            let target = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        }
        try expect(result.resourceCount == 2 && !exists(still) && !exists(motion), "both Live Photo halves move together")
        try expect(
            exists(archive.appendingPathComponent("live.jpg")) && exists(archive.appendingPathComponent("live.mov"))
                && exists(archivedOnly) && exists(large) && best.representative.fileName == "large.jpg",
            "archive copies and unselected items must stay"
        )
    }

    // MARK: - Sample library

    static func writeSampleLibrary(to base: URL) async throws {
        let photos = try folder("Photos", base), archive = try folder("Archive", base)
        for seed in 1...6 {
            let scene = SyntheticScene(seed: UInt64(seed)), time = "2024:05:0\(seed) 10:00:00"
            let original = photos.appendingPathComponent("IMG_\(1000 + seed).jpg")
            try write(scene.image(width: 1600, height: 1200), to: original, time: time)
            try FileManager.default.copyItem(at: original, to: folder("Copies", photos)
                .appendingPathComponent("IMG_\(1000 + seed) copy.jpg"))
            try write(
                scene.image(width: 640, height: 480), to: folder("Shared", photos)
                    .appendingPathComponent("shared-\(seed).jpg"), quality: 0.5, time: nil
            )
            for frame in 1...2 {
                try write(
                    scene.image(width: 1600, height: 1200, shift: Double(frame) * 40),
                    to: photos.appendingPathComponent("IMG_\(1000 + seed)_\(frame).jpg"),
                    time: "2024:05:0\(seed) 10:00:0\(frame)"
                )
            }
            if seed <= 2 {
                try FileManager.default.copyItem(at: original, to: archive.appendingPathComponent(original.lastPathComponent))
                try await scene.writeMovie(to: photos.appendingPathComponent("MOV_\(seed).mov"), width: 1280, height: 960)
                try await scene.writeMovie(to: photos.appendingPathComponent("MOV_\(seed)-small.mp4"), width: 640, height: 480)
            }
        }
        let trip = SyntheticScene(seed: 31), videos = try folder("Videos", photos)
        for (name, height, frames, hasCaption) in [
            ("trip.mov", 720, 0..<80, false), ("trip-sent.mp4", 360, 0..<80, false),
            ("trip-cut.mov", 720, 22..<62, false), ("trip-caption.mov", 720, 0..<80, true)
        ] {
            try await trip.writeMovie(
                to: videos.appendingPathComponent(name), width: height * 4 / 3, height: height,
                frames: frames, pace: 6, hasCaption: hasCaption
            )
        }
        try Data("notes".utf8).write(to: photos.appendingPathComponent("notes.txt"))
    }

    /// What a scan forgets about files that are gone, and what it must keep.
    private static func checkMissingFileRecords(in base: URL) async throws {
        let root = try folder("root", base), other = try folder("other", base)
        let names = ["stay.jpg", "gone.jpg", "gone-hashed.jpg", "gone-hashed copy.jpg"]
        for (index, name) in names.enumerated() {
            try write(SyntheticScene(seed: UInt64(60 + min(index, 2))).image(width: 320, height: 240),
                      to: root.appendingPathComponent(name), time: nil)
        }
        try write(SyntheticScene(seed: 70).image(width: 320, height: 240), to: other.appendingPathComponent("away.jpg"), time: nil)
        let catalog = base.appendingPathComponent("c.sqlite3")
        func scan(_ urls: [URL]) async throws -> ScanReport {
            try await ArchiveScanner(catalogURL: catalog).scan(roots: urls.map { ScanRoot(url: $0, kind: .inbox) })
        }
        func sql(_ statement: String) throws -> String {
            let process = Process(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
            process.arguments = [catalog.path, statement]
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let known = "SELECT group_concat(file_name, ',') FROM (SELECT file_name FROM resources ORDER BY file_name)"
        let compared = "SELECT group_concat(file_name, ',') FROM (SELECT file_name FROM resources r "
            + "JOIN similarity_features f ON f.resource_id = r.id ORDER BY file_name)"

        _ = try await SimilarMediaFinder.find(in: scan([root, other]), catalogURL: catalog)
        for name in names.dropFirst() { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        try FileManager.default.removeItem(at: other.appendingPathComponent("away.jpg"))
        _ = try await scan([root])
        try expect(try sql(compared) == "away.jpg,stay.jpg", "comparison results of missing files should go at once")
        try expect(try sql("SELECT count(*) FROM resources") == "5", "records of missing files should stay for a while")

        _ = try sql("UPDATE scan_sessions SET started_at = started_at - 91 * 86400, completed_at = completed_at - 91 * 86400")
        _ = try await scan([root])
        try expect(
            try sql(known) == "away.jpg,gone-hashed copy.jpg,gone-hashed.jpg,stay.jpg",
            "old records should go, except hashed ones and those of folders that were not scanned"
        )
        _ = try await scan([other])
        try expect(try sql(known).hasPrefix("away.jpg"), "a folder that comes up empty proves nothing")
        try expect(try sql("PRAGMA foreign_key_check") == "", "no dangling references")

        try expect(try SimilarityCache.size(catalogURL: catalog) > 0, "the cache should report its size")
        try SimilarityCache.clear(catalogURL: catalog)
        try expect(try SimilarityCache.size(catalogURL: catalog) == 0, "the cache should be empty after clearing")
    }

    /// Closing the last connection locks the catalog briefly. Opening it at that moment, as the app
    /// does between a cleanup, the scan after it and the reload, must wait instead of failing.
    private static func checkOverlappingCatalogUse(in base: URL) async throws {
        let catalog = base.appendingPathComponent("c.sqlite3")
        _ = try ArchiveScanner(catalogURL: catalog)
        try await withThrowingTaskGroup(of: Void.self) { tasks in
            for _ in 0..<4 {
                tasks.addTask { for _ in 0..<50 { _ = try ArchiveScanner(catalogURL: catalog) } }
            }
            try await tasks.waitForAll()
        }
    }

    // MARK: - Helpers

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw SelfTestFailure(message) }
    }

    private static func convertWithFFmpeg(_ source: URL, to destination: URL) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "ffmpeg", "-nostdin", "-v", "error", "-i", source.path, "-c:v", "mpeg4", "-q:v", "3", destination.path
        ]
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private static func folder(_ name: String, _ parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func write(
        _ image: CGImage,
        to url: URL,
        type: String = "public.jpeg",
        quality: Double = 0.9,
        time: String?,
        contentIdentifier: String? = nil
    ) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw SelfTestFailure("could not create \(type)")
        }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let time { properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifDateTimeOriginal: time] }
        if let contentIdentifier { properties[kCGImagePropertyMakerAppleDictionary] = ["17": contentIdentifier] }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw SelfTestFailure("could not write \(type)") }
    }
}

/// A repeatable generated landscape: gradient sky, layered hills and scattered shapes.
struct SyntheticScene {
    let seed: UInt64

    func image(width: Int, height: Int, shift: Double = 0, hasCaption: Bool = false) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
        )!
        draw(in: context, width: width, height: height, shift: shift)
        if hasCaption {
            let unit = Double(width) / 960
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 60 * unit, y: 20 * unit, width: 200 * unit, height: 30 * unit))
        }
        return context.makeImage()!
    }

    /// Always drawn in a 960×720 space so each size shows the same picture.
    func draw(in context: CGContext, width: Int, height: Int, shift: Double) {
        var state = seed &* 0x9E37_79B9_7F4A_7C15
        func random() -> Double {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Double(state % 10_000) / 10_000
        }
        func color() -> CGColor { CGColor(srgbRed: random(), green: random(), blue: random(), alpha: 1) }
        context.saveGState()
        context.scaleBy(x: Double(width) / 960, y: Double(height) / 720)
        context.setFillColor(color())
        context.fill(CGRect(x: 0, y: 0, width: 960, height: 720))
        for layer in 0..<4 {
            context.setFillColor(color())
            let base = 520 - Double(layer) * 130, swing = 40 + random() * 80
            let phase = random() * 6, wave = 90 + random() * 140
            context.move(to: CGPoint(x: 0, y: 0))
            for x in stride(from: 0.0, through: 960, by: 8) {
                context.addLine(to: CGPoint(x: x, y: base + sin((x + shift) / wave + phase) * swing))
            }
            context.addLine(to: CGPoint(x: 960, y: 0))
            context.fillPath()
        }
        for index in 0..<14 {
            context.setFillColor(color())
            let size = 30 + random() * 130
            let rect = CGRect(x: random() * 900 - shift, y: random() * 660, width: size, height: size * (0.5 + random()))
            index.isMultiple(of: 2) ? context.fillEllipse(in: rect) : context.fill(rect)
        }
        context.restoreGState()
    }

    func writeMovie(
        to url: URL, width: Int, height: Int, frames: Range<Int> = 0..<20, pace: Double = 12,
        hasCaption: Bool = false, passerby: Double? = nil
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mp4" ? .mp4 : .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ]
        if height < 720 {
            // Without tags, macOS reads small video with other colours than large video.
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for frame in frames {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [
                kCVPixelBufferIOSurfacePropertiesKey: [:]
            ] as CFDictionary, &buffer)
            guard let buffer else { throw SelfTestFailure("could not create a movie frame") }
            CVPixelBufferLockBaseAddress(buffer, [])
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            )!
            draw(in: context, width: width, height: height, shift: Double(frame) * pace)
            let unit = Double(width) / 960
            if hasCaption {
                context.setFillColor(CGColor(gray: 1, alpha: 1))
                context.fill(CGRect(x: 60 * unit, y: 60 * unit, width: 300 * unit, height: 90 * unit))
            }
            if let passerby {
                context.setFillColor(CGColor(gray: 0.1, alpha: 1))
                let x = (sin(Double(frame) / 13 * passerby + passerby) + 1) * 400
                context.fill(CGRect(x: x * unit, y: 200 * unit, width: 120 * unit, height: 300 * unit))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            try await receiver.append(
                CVReadOnlyPixelBuffer(unsafeBuffer: buffer),
                with: CMTime(value: CMTimeValue(frame - frames.lowerBound), timescale: 10)
            )
        }
        receiver.finish()
        await writer.finishWriting()
        guard writer.status == .completed else { throw SelfTestFailure("could not finish a synthetic movie") }
    }
}
