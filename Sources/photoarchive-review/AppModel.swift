import AppKit
import Observation
import PhotoArchiveCore

@MainActor
@Observable
final class AppModel {
    enum Activity: Equatable {
        case loading
        case scanning
        case verifying
        case comparing
        case moving

        var title: String {
            switch self {
            case .loading: "불러오는 중"
            case .scanning: "폴더를 검사하는 중"
            case .verifying: "파일 내용을 확인하는 중"
            case .comparing: "사진과 동영상을 비교하는 중"
            case .moving: "파일을 옮기는 중"
            }
        }
    }

    struct PendingCleanup: Identifiable {
        let id = UUID()
        let category: ReviewCategory
        /// Item IDs by group. Marks outside these stay as they are.
        let items: [String: Set<String>]
        let summary: DuplicateReviewCleanupReport
    }

    /// Everything read from one finished scan.
    private struct Snapshot: Sendable {
        let report: ScanReport
        let plan: ReconciliationPlan
        let presentation: DuplicateReviewPresentation
    }

    private(set) var roots: [RegisteredRootReport] = []
    private(set) var findings: [IntegrityFinding] = []
    private(set) var skippedLibraries: [String] = []
    private(set) var groups: [ReviewCategory: [ReviewGroup]] = [:]
    private(set) var activity: Activity? = .loading
    private(set) var progress: ScanProgress?
    private(set) var hasComparedSimilar = false
    private(set) var unreadableSimilarCount = 0
    private(set) var notice: String?
    var sensitivity = SimilaritySensitivity.standard
    var marked: [ReviewCategory: [String: Set<String>]] = [:]
    var pendingCleanup: PendingCleanup?
    var errorMessage: String?
    /// Where cleanup sends files, for wording. The move itself reads the setting again.
    var movesToTrash = (try? PhotoArchiveSettingsStore.load())?.duplicateCleanupDestination.kind != .customQuarantine

    private var snapshot: Snapshot?
    private var similar: SimilarMediaReport?
    private var task: Task<Void, Never>?
    private let catalogURL: URL

    init() {
        // A separate catalog lets the app be tried on sample folders without touching the real one.
        catalogURL = ProcessInfo.processInfo.environment["PHOTOARCHIVE_CATALOG"]
            .map { URL(fileURLWithPath: $0) } ?? PhotoArchivePaths.defaultCatalogURL
        run(.loading) { try await self.reload() }
    }

    var report: ScanReport? { snapshot?.report }
    var isBusy: Bool { activity != nil }
    var scannableRoots: [RegisteredRootReport] { roots.filter { $0.state == .active && $0.isAvailable } }
    var canScan: Bool { !isBusy && !scannableRoots.isEmpty }
    var canCancel: Bool { activity == .scanning || activity == .verifying || activity == .comparing }

    // MARK: - Scanning

    func scan() {
        run(.scanning) { try await self.performScan() }
    }

    /// Reads every byte again and compares it with what was recorded before.
    func verifyContents() {
        run(.verifying) { try await self.performScan(readEverything: true) }
    }

    func compareSimilar() {
        run(.comparing) { try await self.performComparison() }
    }

    func cancel() { task?.cancel() }

    private func performScan(readEverything: Bool = false) async throws {
        let inputs = scannableRoots.map {
            ScanRoot(url: URL(fileURLWithPath: $0.canonicalPath), kind: $0.kind, provenance: $0.provenance)
        }
        let catalogURL = catalogURL
        let options = ScanOptions(
            computeArchiveIntegrityPreconditions: readEverything,
            reuseExactHashCache: !readEverything,
            progressHandler: progressHandler()
        )
        let scan = try await Self.background {
            try await ArchiveScanner(catalogURL: catalogURL).scan(roots: inputs, options: options)
        }
        let labels = Dictionary(uniqueKeysWithValues: scan.roots.map { ($0.rootID, $0.label) })
        skippedLibraries = scan.warnings.filter { $0.code == "photo_library_skipped" }.map {
            [$0.rootID.flatMap { labels[$0] }, $0.relativePath].compactMap(\.self).joined(separator: " › ")
        }
        try await reload()
        if readEverything {
            notice = findings.isEmpty ? "모든 파일이 기록된 내용과 같습니다." : nil
        }
    }

    private func performComparison() async throws {
        guard let report = snapshot?.report else { return }
        let catalogURL = catalogURL, sensitivity = sensitivity, handler = progressHandler()
        let result = try await Self.background {
            try await SimilarMediaFinder.find(
                in: report, sensitivity: sensitivity, catalogURL: catalogURL, progressHandler: handler
            )
        }
        let rootPaths = Dictionary(uniqueKeysWithValues: report.roots.map { ($0.rootID, $0.canonicalPath) })
        similar = result
        hasComparedSimilar = true
        unreadableSimilarCount = result.unreadableCount
        for (category, kind) in [(ReviewCategory.similarPhotos, MediaKind.image), (.similarVideos, .video)] {
            setGroups(result.groups.filter { $0.mediaKind == kind }.map {
                ReviewGroup(similar: $0, report: report, rootPaths: rootPaths)
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }, for: category)
        }
    }

    private func reload() async throws {
        let catalogURL = catalogURL
        let (roots, findings, snapshot) = try await Self.background {
            let scanner = try ArchiveScanner(catalogURL: catalogURL)
            let roots = try RootRegistry.list(catalogURL: catalogURL)
            guard let report = try scanner.latestReusableDuplicateReviewScanReport() else {
                return (roots, try scanner.integrityFindings(), Snapshot?.none)
            }
            let plan = ReconciliationPlanner.makePlan(from: report)
            let presentation = DuplicateReviewPresentationBuilder.makePresentation(report: report, plan: plan)
            return (roots, try scanner.integrityFindings(), Snapshot(report: report, plan: plan, presentation: presentation))
        }
        self.roots = roots
        self.findings = findings
        let isNewScan = snapshot?.report.sessionID != self.snapshot?.report.sessionID
        self.snapshot = snapshot
        setGroups(snapshot?.presentation.items.compactMap(ReviewGroup.init(duplicate:)) ?? [], for: .duplicates)
        if isNewScan {
            let hadCompared = hasComparedSimilar
            similar = nil
            hasComparedSimilar = false
            groups[.similarPhotos] = nil
            groups[.similarVideos] = nil
            // Already decoded files come from the cache, so repeating this is quick.
            if hadCompared, snapshot != nil {
                activity = .comparing
                progress = nil
                try await performComparison()
            }
        }
    }

    private func setGroups(_ new: [ReviewGroup], for category: ReviewCategory) {
        groups[category] = new
        let old = marked[category] ?? [:]
        guard !old.isEmpty else { return }
        // Duplicate groups are renumbered by every scan, so their marks follow the files.
        let everyMark = old.values.reduce(into: Set<String>()) { $0.formUnion($1) }
        marked[category] = new.reduce(into: [:]) { result, group in
            let marks = (category.isSimilar ? old[group.id] ?? [] : everyMark)
                .intersection(group.movableItems.map(\.id))
            if !marks.isEmpty, marks.count < group.items.count { result[group.id] = marks }
        }
    }

    // MARK: - Choosing

    func isMarked(_ item: ReviewItem, in group: ReviewGroup, _ category: ReviewCategory) -> Bool {
        marked[category]?[group.id]?.contains(item.id) ?? false
    }

    /// The last remaining item of a group cannot be marked.
    func canMark(_ item: ReviewItem, in group: ReviewGroup, _ category: ReviewCategory) -> Bool {
        guard item.lockReason == nil, !isBusy else { return false }
        return isMarked(item, in: group, category)
            || (marked[category]?[group.id]?.count ?? 0) + 1 < group.items.count
    }

    func toggle(_ item: ReviewItem, in group: ReviewGroup, _ category: ReviewCategory) {
        guard canMark(item, in: group, category) else { return }
        var ids = marked[category]?[group.id] ?? []
        if ids.remove(item.id) == nil { ids.insert(item.id) }
        marked[category, default: [:]][group.id] = ids.isEmpty ? nil : ids
    }

    func hasSuggestions(_ category: ReviewCategory) -> Bool {
        groups[category]?.contains { $0.movableItems.contains(where: \.isSuggestedForCleanup) } ?? false
    }

    /// Suggested are byte-identical copies, and versions of one photo or video that have
    /// nothing the one to keep lacks. Different shots are always a person's choice.
    func markSuggested(_ category: ReviewCategory) {
        for group in groups[category] ?? [] where marked[category]?[group.id] == nil {
            let ids = Set(group.movableItems.filter(\.isSuggestedForCleanup).map(\.id))
            if !ids.isEmpty, ids.count < group.items.count { marked[category, default: [:]][group.id] = ids }
        }
    }

    func clearMarks(_ category: ReviewCategory) { marked[category] = nil }

    func markedItems(_ category: ReviewCategory) -> [ReviewItem] {
        guard let marks = marked[category], !marks.isEmpty else { return [] }
        return (groups[category] ?? []).flatMap { group in
            group.items.filter { marks[group.id]?.contains($0.id) ?? false }
        }
    }

    // MARK: - Moving

    func prepareCleanup(_ category: ReviewCategory) {
        prepareCleanup(category, items: marked[category] ?? [:])
    }

    /// Moves one item right away, leaving what is marked elsewhere alone.
    func prepareCleanup(of item: ReviewItem, in group: ReviewGroup, _ category: ReviewCategory) {
        guard canMark(item, in: group, category) else { return }
        prepareCleanup(category, items: [group.id: [item.id]])
    }

    private func prepareCleanup(_ category: ReviewCategory, items: [String: Set<String>]) {
        run(.moving) {
            self.pendingCleanup = PendingCleanup(
                category: category, items: items,
                summary: try await self.clean(category, items: items, apply: false)
            )
        }
    }

    func confirmCleanup(_ pending: PendingCleanup) {
        run(.moving) {
            let result = try await self.clean(pending.category, items: pending.items, apply: true)
            for (groupID, ids) in pending.items {
                let rest = (self.marked[pending.category]?[groupID] ?? []).subtracting(ids)
                self.marked[pending.category]?[groupID] = rest.isEmpty ? nil : rest
            }
            self.activity = .scanning
            // Reported first, so a failing rescan cannot hide that the move succeeded.
            self.notice = "파일 \(result.resourceCount)개를 \(Self.destinationPhrase(result)) 옮겼습니다."
            try await self.performScan()
        }
    }

    static func destinationPhrase(_ report: DuplicateReviewCleanupReport) -> String {
        report.destinationKind == .systemTrash ? "휴지통으로" : "지정한 폴더로"
    }

    private func clean(
        _ category: ReviewCategory, items marks: [String: Set<String>], apply: Bool
    ) async throws -> DuplicateReviewCleanupReport {
        guard let snapshot else { throw DuplicateReviewCleanupError.noDecisions }
        let destination = try PhotoArchiveSettingsStore.resolvedDestination(
            PhotoArchiveSettingsStore.load().duplicateCleanupDestination
        )
        let catalogURL = catalogURL
        if category.isSimilar {
            guard let similar else { throw SimilarMediaCleanupError.nothingSelected }
            let ids = marks.values.reduce(into: Set<String>()) { $0.formUnion($1) }
            return try await Self.background {
                let perform = apply ? SimilarMediaCleanupExecutor.apply : SimilarMediaCleanupExecutor.preflight
                return try perform(snapshot.report, similar, ids, destination, catalogURL)
            }
        }
        let decisions = snapshot.presentation.items.compactMap { item -> DuplicateReviewDecision? in
            guard let ids = marks[item.id], !ids.isEmpty else { return nil }
            return DuplicateReviewDecision(
                itemID: item.id,
                subjectID: item.subjectID,
                sourceItemIDs: item.sourceItemIDs,
                keptResourceIDs: item.copies.filter { !ids.contains($0.id) }.flatMap(\.resources).map(\.id),
                cleanupResourceIDs: item.copies.filter { ids.contains($0.id) }.flatMap(\.resources).map(\.id)
            )
        }
        if apply, catalogURL == PhotoArchivePaths.defaultCatalogURL {
            // Lets `photoarchive review-decisions` show an agent what was chosen, by opaque ID.
            try DuplicateReviewDecisionStore.save(
                DuplicateReviewDecisionBundle(sessionID: snapshot.report.sessionID, decisions: decisions)
            )
        }
        return try await Self.background {
            let perform = apply ? DuplicateReviewCleanupExecutor.apply : DuplicateReviewCleanupExecutor.preflight
            return try perform(snapshot.report, snapshot.plan, decisions, [], destination, catalogURL)
        }
    }

    // MARK: - Folders and file condition

    func addFolders(_ urls: [URL]) {
        updateRoots { catalogURL in
            for url in urls { try RootRegistry.addComparisonRoot(url: url, catalogURL: catalogURL) }
        }
    }

    func setPurpose(_ purpose: RootUserPurpose, for root: RegisteredRootReport) {
        updateRoots { _ = try RootRegistry.setUserPurpose(target: root.rootID, purpose: purpose, catalogURL: $0) }
    }

    func setIncluded(_ included: Bool, for root: RegisteredRootReport) {
        updateRoots {
            _ = try RootRegistry.setState(target: root.rootID, state: included ? .active : .inactive, catalogURL: $0)
        }
    }

    func removeFolder(_ root: RegisteredRootReport) {
        updateRoots { _ = try RootRegistry.remove(target: root.rootID, catalogURL: $0) }
    }

    func accept(_ finding: IntegrityFinding) {
        updateRoots { try ArchiveScanner(catalogURL: $0).acceptIntegrityFinding(finding) }
    }

    func similarityCacheSize() async -> Int64 {
        let catalogURL = catalogURL
        return (try? await Self.background { try SimilarityCache.size(catalogURL: catalogURL) }) ?? 0
    }

    func clearSimilarityCache() {
        updateRoots { try SimilarityCache.clear(catalogURL: $0) }
    }

    private func updateRoots(_ change: @escaping @Sendable (URL) throws -> Void) {
        let catalogURL = catalogURL
        run(.loading) {
            try await Self.background { try change(catalogURL) }
            try await self.reload()
        }
    }

    // MARK: - Running work

    /// One operation at a time; the catalog lock rejects overlapping work anyway.
    private func run(_ activity: Activity, _ work: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        self.activity = activity
        progress = nil
        if activity != .loading { notice = nil }
        task = Task {
            do {
                try await work()
            } catch is CancellationError {
            } catch {
                errorMessage = UserMessage.text(for: error)
            }
            self.activity = nil
            progress = nil
            task = nil
        }
    }

    private func progressHandler() -> ScanProgressHandler {
        { [weak self] value in
            Task { @MainActor in
                if self?.canCancel == true { self?.progress = value }
            }
        }
    }

    /// Runs off the main actor while keeping cancellation connected to the caller.
    private nonisolated static func background<T: Sendable>(
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}
