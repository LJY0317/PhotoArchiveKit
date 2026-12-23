import Darwin
import Foundation
import PhotoArchiveCore

private let version = "0.1.0-dev"

@main
struct PhotoArchiveCLI {
    static func main() async {
        let invocation = CommandLine.arguments.dropFirst()
        guard let command = invocation.first else {
            printHelp()
            return
        }
        let arguments = Array(invocation.dropFirst())
        do {
            switch command {
            case "scan":
                try await runScan(arguments, mode: .scan)
            case "archive-coverage":
                try await runScan(arguments, mode: .archiveCoverage)
            case "plan":
                try await runScan(arguments, mode: .plan)
            case "duplicate-review":
                try await runScan(arguments, mode: .duplicateReview)
            case "similar":
                try await runSimilar(arguments)
            case "review-decisions":
                try runReviewDecisions(arguments)
            case "organize-plan":
                try await runScan(arguments, mode: .organizePlan)
            case "archive-plan":
                try await runScan(arguments, mode: .archivePlan)
            case "archive-copy":
                try await runArchiveCopy(arguments)
            case "archive-index":
                try await runArchiveIndex(arguments)
            case "organize":
                try await runScan(arguments, mode: .organize)
            case "quarantine":
                try await runScan(arguments, mode: .quarantine)
            case "restore-quarantine":
                try runRestoreQuarantine(arguments)
            case "cleanup-empty-dirs":
                try runCleanupEmptyDirectories(arguments)
            case "catalog":
                try runCatalog(arguments)
            case "root":
                try runRoot(arguments)
            case "settings":
                try runSettings(arguments)
            case "doctor":
                try runDoctor(arguments)
            case "version", "--version", "-v":
                print("PhotoArchiveKit \(version)")
            case "help", "--help", "-h":
                printHelp()
            default:
                throw CLIError(detail: "Unknown command: \(command)")
            }
        } catch {
            // A parser can fail before reaching the privacy flag.
            let message = invocation.contains("--agent-json")
                ? agentErrorMessage(error)
                : error.localizedDescription
            writeStandardError("error: \(message)\n")
            exit(1)
        }
    }

    private static func agentErrorMessage(_ error: Error) -> String {
        switch error {
        case let error as CLIError:
            return error.agentMessage ?? "Invalid command or arguments. See --help."
        case DuplicateReviewWorkspaceError.outputAlreadyExists:
            return "Duplicate review output already exists."
        case RootRegistryError.rootNotFound:
            return "No catalog root matches the supplied target."
        case RootRegistryError.rootPathNotDirectory:
            return "The supplied root is not an existing directory."
        default:
            return "The operation failed. Local error details are hidden in --agent-json mode."
        }
    }

    private enum JSONOutputMode {
        case text
        case json
        case agentJSON
    }

    private struct JSONOutputOptions {
        private var requestsJSON = false
        private var requestsAgentJSON = false

        var mode: JSONOutputMode {
            if requestsAgentJSON { return .agentJSON }
            if requestsJSON { return .json }
            return .text
        }

        mutating func consume(_ argument: String) {
            switch argument {
            case "--json":
                requestsJSON = true
            case "--agent-json":
                requestsAgentJSON = true
            default:
                break
            }
        }

        func validate() throws {
            if requestsJSON && requestsAgentJSON {
                throw CLIError("Use either --json or --agent-json, not both.")
            }
        }

        func write(
            json: () throws -> Void,
            agentJSON: () throws -> Void,
            text: () -> Void
        ) throws {
            switch mode {
            case .text:
                text()
            case .json:
                try json()
            case .agentJSON:
                try agentJSON()
            }
        }
    }

    private static func runArchiveCopy(_ arguments: [String]) async throws {
        var catalogURL: URL?
        var destinationURL: URL?
        var rootBindings: [ArchiveCopyRootBinding] = []
        var apply = false
        var outputOptions = JSONOutputOptions()
        var planPaths: [String] = []

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--catalog":
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--to":
                destinationURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--bind-root":
                rootBindings.append(try parseArchiveCopyRootBinding(
                    try value(after: argument, at: &index, in: arguments)
                ))
            case "--apply":
                apply = true
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--help", "-h":
                printArchiveCopyHelp()
                return
            default:
                if argument.hasPrefix("-") {
                    throw CLIError(detail: "Unknown archive-copy option: \(argument)")
                }
                planPaths.append(argument)
            }
            index += 1
        }

        guard planPaths.count == 1 else {
            throw CLIError("archive-copy requires exactly one immutable archive plan path.")
        }
        try outputOptions.validate()

        let planURL = fileURL(planPaths[0])
        let report: ArchiveCopyReport
        if apply {
            report = try await ArchiveCopyExecutor.apply(
                planURL: planURL,
                rootBindings: rootBindings,
                destinationURL: destinationURL,
                catalogURL: catalogURL
            )
        } else {
            report = try ArchiveCopyExecutor.preflight(
                planURL: planURL,
                rootBindings: rootBindings,
                destinationURL: destinationURL,
                catalogURL: catalogURL
            )
        }

        try outputOptions.write(
            json: { try printJSON(report) },
            agentJSON: { try printJSON(AgentSafeArchiveCopyReport(report: report)) },
            text: { printArchiveCopyReport(report) }
        )
    }

    private static func runArchiveIndex(_ arguments: [String]) async throws {
        var catalogURL = PhotoArchivePaths.defaultCatalogURL
        var apply = false
        var outputOptions = JSONOutputOptions()
        var acceptChanges = false
        var reuseMetadataCache = true
        var reuseHashCache = true
        var showProgress = true
        var maxConcurrency = min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 8)
        var paths: [String] = []

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--catalog":
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--apply":
                apply = true
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--fresh":
                reuseMetadataCache = false
                reuseHashCache = false
            case "--accept-changes":
                acceptChanges = true
            case "--no-progress":
                showProgress = false
            case "--jobs":
                let raw = try value(after: argument, at: &index, in: arguments)
                guard let value = Int(raw), value > 0, value <= 64 else {
                    throw CLIError("--jobs must be between 1 and 64.")
                }
                maxConcurrency = value
            case "--help", "-h":
                printArchiveIndexHelp()
                return
            default:
                if argument.hasPrefix("-") {
                    throw CLIError(detail: "Unknown archive-index option: \(argument)")
                }
                paths.append(argument)
            }
            index += 1
        }

        guard paths.count == 1 else {
            throw CLIError("archive-index requires exactly one existing archive root path.")
        }
        try outputOptions.validate()

        let progressRenderer = ScanProgressRenderer(enabled: showProgress)
        defer { progressRenderer.finish() }
        let progressHandler: ScanProgressHandler?
        if showProgress {
            progressHandler = { progress in
                progressRenderer.render(progress)
            }
        } else {
            progressHandler = nil
        }
        let report = try await ArchiveRootIndexer.run(
            rootURL: fileURL(paths[0]),
            catalogURL: catalogURL,
            writeSnapshot: apply,
            acceptChanges: acceptChanges,
            reuseMetadataCache: reuseMetadataCache,
            reuseHashCache: reuseHashCache,
            maxConcurrentProbes: maxConcurrency,
            progressHandler: progressHandler
        )
        try outputOptions.write(
            json: { try printJSON(report) },
            agentJSON: { try printJSON(AgentSafeArchiveRootInventoryReport(report: report)) },
            text: { printArchiveRootInventoryReport(report) }
        )
    }

    private struct SimilarOutput: Encodable {
        struct Group: Encodable {
            struct Member: Encodable {
                let assetID: String
                let isBestQuality: Bool
                let isLivePhoto: Bool
                let pixelWidth: Int
                let pixelHeight: Int
                let duration: Double?
                let advice: VideoAdvice?
                let files: [String]
            }
            let groupID: String
            let kind: SimilarMediaKind
            let mediaKind: MediaKind
            let recommendedAssetID: String?
            let members: [Member]
        }
        let schemaVersion = 1
        let sessionID: String
        let analyzedCount: Int
        let reusedCount: Int
        let unreadableCount: Int
        let groups: [Group]
        let filesModified = false

        init(scan: ScanReport, similar: SimilarMediaReport) {
            let rootPaths = Dictionary(uniqueKeysWithValues: scan.roots.map { ($0.rootID, $0.canonicalPath) })
            sessionID = similar.sessionID
            analyzedCount = similar.analyzedCount
            reusedCount = similar.reusedCount
            unreadableCount = similar.unreadableCount
            groups = similar.groups.map { group in
                Group(
                    groupID: group.id,
                    kind: group.kind,
                    mediaKind: group.mediaKind,
                    recommendedAssetID: group.recommendedAssetID,
                    members: group.members.map { member in
                        Group.Member(
                            assetID: member.assetID,
                            isBestQuality: member.isBestQuality,
                            isLivePhoto: member.isLivePhoto,
                            pixelWidth: member.pixelWidth,
                            pixelHeight: member.pixelHeight,
                            duration: member.duration,
                            advice: member.advice,
                            files: member.resources.map { (rootPaths[$0.rootID] ?? "") + "/" + $0.relativePath }
                        )
                    }
                )
            }
        }
    }

    /// Read-only. Similarity never becomes cleanup authority on the command line.
    private static func runSimilar(_ arguments: [String]) async throws {
        var catalogURL = PhotoArchivePaths.defaultCatalogURL
        var outputOptions = JSONOutputOptions()
        var summaryOnly = false
        var showProgress = true
        var sensitivity = SimilaritySensitivity.standard
        var paths: [String] = []

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--catalog":
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--summary":
                summaryOnly = true
            case "--no-progress":
                showProgress = false
            case "--sensitivity":
                let raw = try value(after: argument, at: &index, in: arguments)
                guard let value = SimilaritySensitivity(rawValue: raw.lowercased()) else {
                    throw CLIError("--sensitivity must be one of: strict, standard, broad.")
                }
                sensitivity = value
            case "--help", "-h":
                printSimilarHelp()
                return
            default:
                if argument.hasPrefix("-") {
                    throw CLIError(detail: "Unknown similar option: \(argument)")
                }
                paths.append(argument)
            }
            index += 1
        }
        try outputOptions.validate()
        if summaryOnly && outputOptions.mode != .agentJSON {
            throw CLIError("--summary requires --agent-json.")
        }

        let progressRenderer = ScanProgressRenderer(enabled: showProgress)
        defer { progressRenderer.finish() }
        let progressHandler: ScanProgressHandler = { progressRenderer.render($0) }
        let scanner = try ArchiveScanner(catalogURL: catalogURL)
        let scan: ScanReport
        if paths.isEmpty {
            guard let latest = try scanner.latestReusableActiveRootsDuplicateReviewScanReport() else {
                throw CLIError("No complete scan matches the active roots. Supply PATH arguments to scan them now.")
            }
            scan = latest
        } else {
            let registered = Dictionary(
                try RootRegistry.list(catalogURL: catalogURL).map { ($0.canonicalPath, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            scan = try await scanner.scan(
                roots: paths.map { path in
                    let url = fileURL(path)
                    let root = registered[url.path]
                    return ScanRoot(
                        url: url,
                        kind: root?.kind ?? .inbox,
                        provenance: root?.provenance ?? .unknown
                    )
                },
                options: ScanOptions(progressHandler: progressHandler)
            )
        }
        let similar = try await SimilarMediaFinder.find(
            in: scan,
            sensitivity: sensitivity,
            catalogURL: catalogURL,
            progressHandler: progressHandler
        )
        progressRenderer.finish()
        try outputOptions.write(
            json: { try printJSON(SimilarOutput(scan: scan, similar: similar)) },
            agentJSON: { try printJSON(AgentSafeSimilarMediaReport(report: similar, includeGroups: !summaryOnly)) },
            text: {
                for group in SimilarOutput(scan: scan, similar: similar).groups {
                    let kind = switch group.kind {
                    case .sameContent: "Same content"
                    case .sameFootage: "Same footage"
                    case .sameMoment: "Same moment"
                    }
                    print("\(kind) (\(group.mediaKind.rawValue))")
                    for member in group.members {
                        let isBest = member.isBestQuality && group.kind != .sameMoment
                        let notes = [
                            "\(member.pixelWidth)x\(member.pixelHeight)",
                            member.duration.map { String(format: "%.1fs", $0) },
                            isBest ? "highest quality" : nil,
                            member.advice?.rawValue.replacingOccurrences(of: "_", with: " ")
                        ]
                        print("  " + notes.compactMap(\.self).joined(separator: "  "))
                        member.files.forEach { print("    \($0)") }
                    }
                }
                print("Similar groups: \(similar.groups.count) from \(similar.analyzedCount) items")
                if similar.unreadableCount > 0 { print("Could not be compared: \(similar.unreadableCount)") }
                print("No files were modified.")
            }
        )
    }

    private static func printSimilarHelp() {
        print(
            """
            Usage:
              photoarchive similar [options] [PATH ...]

            Finds photos and videos that look alike without being byte-identical. Without PATH it
            uses the latest complete scan of the active roots; with PATH it scans them first.
            "same_content" is one picture or video saved at another size, quality or format.
            "same_footage" is one video in versions of different length or editing.
            "same_moment" is a burst, retake or edited version taken close together.
            For versions of one video, "redundant" ones are fully contained in the one marked
            "keep"; any other entry says what removing it would lose.
            Read-only: choose what to remove in the app, where every item can be compared.

            Options:
              --sensitivity LEVEL  strict, standard, or broad (default: standard)
              --catalog PATH       SQLite catalog
              --no-progress        Disable progress output on stderr
              --json               Print local diagnostic JSON including file paths
              --agent-json         Print opaque group and item IDs only
              --summary            With --agent-json, print counts only
              --help               Show this help
            """
        )
    }

    private static func runRestoreQuarantine(_ arguments: [String]) throws {
        var catalogURL = PhotoArchivePaths.defaultCatalogURL
        var apply = false
        var outputOptions = JSONOutputOptions()
        var manifestPaths: [String] = []

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--catalog":
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--apply":
                apply = true
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--help", "-h":
                printRestoreQuarantineHelp()
                return
            default:
                if argument.hasPrefix("-") {
                    throw CLIError(detail: "Unknown restore-quarantine option: \(argument)")
                }
                manifestPaths.append(argument)
            }
            index += 1
        }

        guard manifestPaths.count == 1 else {
            throw CLIError("restore-quarantine requires exactly one manifest.json path.")
        }
        try outputOptions.validate()

        let manifestURL = fileURL(manifestPaths[0])
        let report = try apply
            ? QuarantineRestoreExecutor.apply(manifestURL: manifestURL, catalogURL: catalogURL)
            : QuarantineRestoreExecutor.preflight(manifestURL: manifestURL, catalogURL: catalogURL)

        try outputOptions.write(
            json: { try printJSON(report) },
            agentJSON: { try printJSON(AgentSafeQuarantineRestoreReport(report: report)) },
            text: { printQuarantineRestoreReport(report) }
        )
    }

    private static func runCleanupEmptyDirectories(_ arguments: [String]) throws {
        var catalogURL = PhotoArchivePaths.defaultCatalogURL
        var apply = false
        var outputOptions = JSONOutputOptions()
        var manifestPaths: [String] = []

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--catalog":
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--apply":
                apply = true
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--help", "-h":
                printCleanupEmptyDirectoriesHelp()
                return
            default:
                if argument.hasPrefix("-") {
                    throw CLIError(detail: "Unknown cleanup-empty-dirs option: \(argument)")
                }
                manifestPaths.append(argument)
            }
            index += 1
        }

        guard manifestPaths.count == 1 else {
            throw CLIError("cleanup-empty-dirs requires exactly one organization.json path.")
        }
        try outputOptions.validate()

        let manifestURL = fileURL(manifestPaths[0])
        let report = try apply
            ? EmptyDirectoryCleanupExecutor.apply(
                organizationManifestURL: manifestURL,
                catalogURL: catalogURL
            )
            : EmptyDirectoryCleanupExecutor.preflight(
                organizationManifestURL: manifestURL,
                catalogURL: catalogURL
            )

        try outputOptions.write(
            json: { try printJSON(report) },
            agentJSON: { try printJSON(AgentSafeEmptyDirectoryCleanupReport(report: report)) },
            text: { printEmptyDirectoryCleanupReport(report) }
        )
    }

    private static func runCatalog(_ arguments: [String]) throws {
        guard let action = arguments.first else {
            printCatalogHelp()
            return
        }
        let rest = Array(arguments.dropFirst())
        switch action {
        case "export":
            var catalogURL = PhotoArchivePaths.defaultCatalogURL
            var outputURL: URL?
            var outputOptions = JSONOutputOptions()
            var index = 0
            while index < rest.count {
                let argument = rest[index]
                switch argument {
                case "--catalog":
                    catalogURL = fileURL(try value(after: argument, at: &index, in: rest))
                case "--output":
                    outputURL = fileURL(try value(after: argument, at: &index, in: rest))
                case "--json", "--agent-json":
                    outputOptions.consume(argument)
                case "--help", "-h":
                    printCatalogExportHelp()
                    return
                default:
                    throw CLIError(detail: "Unknown catalog export option: \(argument)")
                }
                index += 1
            }
            guard let outputURL else {
                throw CLIError("catalog export requires --output PATH.")
            }
            try outputOptions.validate()
            let report = try CatalogSnapshotExporter.export(
                catalogURL: catalogURL,
                outputURL: outputURL
            )
            try outputOptions.write(
                json: { try printJSON(report) },
                agentJSON: { try printJSON(AgentSafeCatalogSnapshotReport(report: report)) },
                text: { printCatalogSnapshotReport(report) }
            )

        case "restore":
            var destinationURL: URL?
            var apply = false
            var outputOptions = JSONOutputOptions()
            var snapshotPaths: [String] = []
            var rootBindings: [CatalogRootBinding] = []
            var index = 0
            while index < rest.count {
                let argument = rest[index]
                switch argument {
                case "--to":
                    destinationURL = fileURL(try value(after: argument, at: &index, in: rest))
                case "--bind-root":
                    rootBindings.append(try parseCatalogRootBinding(
                        try value(after: argument, at: &index, in: rest)
                    ))
                case "--apply":
                    apply = true
                case "--json", "--agent-json":
                    outputOptions.consume(argument)
                case "--help", "-h":
                    printCatalogRestoreHelp()
                    return
                default:
                    if argument.hasPrefix("-") {
                        throw CLIError(detail: "Unknown catalog restore option: \(argument)")
                    }
                    snapshotPaths.append(argument)
                }
                index += 1
            }
            guard snapshotPaths.count == 1 else {
                throw CLIError("catalog restore requires exactly one snapshot JSONL path.")
            }
            guard let destinationURL else {
                throw CLIError("catalog restore requires --to PATH.")
            }
            try outputOptions.validate()
            let snapshotURL = fileURL(snapshotPaths[0])
            let report = try apply
                ? CatalogSnapshotRestorer.apply(
                    snapshotURL: snapshotURL,
                    destinationCatalogURL: destinationURL,
                    rootBindings: rootBindings
                )
                : CatalogSnapshotRestorer.preflight(
                    snapshotURL: snapshotURL,
                    destinationCatalogURL: destinationURL,
                    rootBindings: rootBindings
                )
            try outputOptions.write(
                json: { try printJSON(report) },
                agentJSON: { try printJSON(AgentSafeCatalogSnapshotReport(report: report)) },
                text: { printCatalogSnapshotReport(report) }
            )

        case "help", "--help", "-h":
            printCatalogHelp()
        default:
            throw CLIError(detail: "Unknown catalog action: \(action)")
        }
    }

    private enum RootAction: String {
        case list, add, role, enable, disable, remove, inspect
        case initialize = "init"

        var usesCatalog: Bool { self != .inspect && self != .initialize }
    }

    private struct RootMarkerReport: Encodable {
        enum Status: String, Encodable {
            case absent, present, wouldCreate, created
        }

        let status: Status
        let schemaVersion: Int?
    }

    private static func runRoot(_ arguments: [String]) throws {
        guard let name = arguments.first, !["help", "--help", "-h"].contains(name) else {
            printRootHelp()
            return
        }
        guard let action = RootAction(rawValue: name == "set-role" ? "role" : name) else {
            throw CLIError(detail: "Unknown root action: \(name)")
        }

        var catalogURL = PhotoArchivePaths.defaultCatalogURL
        var outputOptions = JSONOutputOptions()
        var includeHistory = false
        var apply = false
        var kind: SourceRootKind?
        var usageRole: RootUsageRole?
        var provenance = SourceProvenance.unknown
        var values: [String] = []
        var index = 1
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--catalog" where action.usesCatalog:
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--all" where action == .list:
                includeHistory = true
            case "--apply" where action == .initialize:
                apply = true
            case "--kind" where action == .add:
                let raw = try value(after: argument, at: &index, in: arguments)
                guard let parsed = SourceRootKind(rawValue: raw) else {
                    throw CLIError("--kind must be one of: inbox, archive, import_source, reference.")
                }
                kind = parsed
            case "--role" where action == .add:
                let raw = try value(after: argument, at: &index, in: arguments)
                guard let parsed = RootUsageRole(rawValue: raw) else {
                    throw CLIError("--role must be one of: staging, primary_library, archive, import_source, reference.")
                }
                usageRole = parsed
            case "--provenance" where action == .add:
                let raw = try value(after: argument, at: &index, in: arguments)
                guard let parsed = SourceProvenance(rawValue: raw) else {
                    throw CLIError(detail: "Unknown --provenance value: \(raw)")
                }
                provenance = parsed
            case "--help", "-h":
                printRootHelp()
                return
            default:
                guard !argument.hasPrefix("-"), action != .list else {
                    throw CLIError(detail: "Unknown root \(action.rawValue) option: \(argument)")
                }
                values.append(argument)
            }
            index += 1
        }
        try outputOptions.validate()

        switch action {
        case .list:
            let reports = try RootRegistry.list(catalogURL: catalogURL, includeHistory: includeHistory)
            try outputOptions.write(
                json: { try printJSON(reports) },
                agentJSON: { try printJSON(reports.map(AgentSafeRegisteredRootReport.init)) },
                text: {
                    guard !reports.isEmpty else {
                        print("No registered roots. Use 'photoarchive root list --all' to show catalog history.")
                        return
                    }
                    print("PhotoArchiveKit registered roots")
                    for report in reports {
                        print("[\(report.state.rawValue)] \(report.rootID) \(report.canonicalPath)")
                        print("  role: \(report.usageRole.rawValue)")
                        print("  kind/provenance: \(report.kind.rawValue) / \(report.provenance.rawValue)")
                        print("  available: \(report.isAvailable)  catalog resources: \(report.currentResourceCount)")
                    }
                }
            )
        case .add:
            guard values.count == 1 else { throw CLIError("Usage: photoarchive root add [options] PATH") }
            if let kind, let usageRole, kind != usageRole.sourceKind {
                throw CLIError("--kind and --role conflict. See 'photoarchive root --help'.")
            }
            let report = try RootRegistry.add(
                url: fileURL(values[0]),
                kind: usageRole?.sourceKind ?? kind ?? .reference,
                provenance: provenance,
                usageRole: usageRole,
                catalogURL: catalogURL
            )
            try writeRootReport(report, options: outputOptions) {
                print("Registered root as active: \(report.canonicalPath)")
                print("Role: \(report.usageRole.rawValue)")
                print("Media files were not modified.")
            }
        case .role:
            guard values.count == 2, let role = RootUsageRole(rawValue: values[1]) else {
                throw CLIError("Usage: photoarchive root role [options] ROOT_ID_OR_PATH ROLE")
            }
            let report = try RootRegistry.setUsageRole(target: values[0], role: role, catalogURL: catalogURL)
            try writeRootReport(report, options: outputOptions) {
                print("Root role is now \(report.usageRole.rawValue): \(report.canonicalPath)")
                print("Media files were not modified. The new policy applies to future plans and reviews.")
            }
        case .enable, .disable:
            guard values.count == 1 else {
                throw CLIError("Usage: photoarchive root enable|disable [options] ROOT_ID_OR_PATH")
            }
            let state: RootRegistrationState = action == .enable ? .active : .inactive
            let report = try RootRegistry.setState(target: values[0], state: state, catalogURL: catalogURL)
            try writeRootReport(report, options: outputOptions) {
                print("Root is now \(report.state.rawValue): \(report.canonicalPath)")
                print("Media files were not modified.")
            }
        case .remove:
            guard values.count == 1 else {
                throw CLIError("Usage: photoarchive root remove [options] ROOT_ID_OR_PATH")
            }
            let report = try RootRegistry.remove(target: values[0], catalogURL: catalogURL)
            try outputOptions.write(
                json: { try printJSON(report) },
                agentJSON: { try printJSON(AgentSafeRootRemovalReport(report: report)) },
                text: {
                    print("Removed root from the current PhotoArchiveKit library.")
                    print("Catalog resources pruned: \(report.prunedResourceCount)")
                    print("Media files were not modified. Minimal root identity/history is retained.")
                }
            )
        case .inspect, .initialize:
            guard values.count == 1 else {
                throw CLIError("Usage: photoarchive root inspect|init [options] PATH")
            }
            let rootURL = fileURL(values[0])
            let report: RootMarkerReport
            if let marker = try RootMarkerStore.readIfPresent(at: rootURL) {
                report = RootMarkerReport(status: .present, schemaVersion: marker.schemaVersion)
            } else if action == .inspect {
                report = RootMarkerReport(status: .absent, schemaVersion: nil)
            } else if apply {
                let marker = try RootMarkerStore.create(at: rootURL)
                report = RootMarkerReport(status: .created, schemaVersion: marker.schemaVersion)
            } else {
                report = RootMarkerReport(status: .wouldCreate, schemaVersion: nil)
            }
            if outputOptions.mode != .text {
                try printJSON(report)
                return
            }
            switch report.status {
            case .present:
                if action == .inspect {
                    print("PhotoArchiveKit root marker: present")
                    if let schemaVersion = report.schemaVersion { print("Schema: \(schemaVersion)") }
                } else {
                    print("PhotoArchiveKit root marker already present. No change needed.")
                }
            case .absent:
                print("PhotoArchiveKit root marker: absent")
            case .wouldCreate:
                print("Dry run: a .photoarchive-root marker would be created in the supplied root.")
                print("No files were modified. Re-run with --apply to create it.")
            case .created:
                print("Created .photoarchive-root marker.")
                print("Media files were not modified.")
            }
        }
    }

    private static func writeRootReport(
        _ report: RegisteredRootReport,
        options: JSONOutputOptions,
        text: () -> Void
    ) throws {
        try options.write(
            json: { try printJSON(report) },
            agentJSON: { try printJSON(AgentSafeRegisteredRootReport(report: report)) },
            text: text
        )
    }

    private static func runSettings(_ arguments: [String]) throws {
        if arguments.isEmpty || arguments == ["show"] {
            let settings = try PhotoArchiveSettingsStore.load()
            print("PhotoArchiveKit settings")
            switch settings.duplicateCleanupDestination.kind {
            case .systemTrash:
                print("Duplicate cleanup destination: system trash")
            case .customQuarantine:
                print("Duplicate cleanup destination: custom quarantine")
                print("Path: \(settings.duplicateCleanupDestination.path ?? "(invalid)")")
            }
            print("Settings file: \(PhotoArchiveSettingsStore.defaultURL.path)")
            return
        }

        if arguments == ["--help"] || arguments == ["-h"] || arguments == ["help"] {
            printSettingsHelp()
            return
        }

        guard arguments.first == "deletion-destination" else {
            throw CLIError("Unknown settings action. Run 'photoarchive settings --help'.")
        }
        let values = Array(arguments.dropFirst())
        var settings = try PhotoArchiveSettingsStore.load()

        if values == ["trash"] || values == ["system-trash"] {
            settings.duplicateCleanupDestination = .systemTrash
        } else if values.count == 2, values[0] == "quarantine" {
            settings.duplicateCleanupDestination = .customQuarantine(path: fileURL(values[1]).path)
        } else {
            throw CLIError(
                "Usage: photoarchive settings deletion-destination trash | quarantine PATH"
            )
        }

        try PhotoArchiveSettingsStore.save(settings)
        switch settings.duplicateCleanupDestination.kind {
        case .systemTrash:
            print("Duplicate cleanup destination is now the macOS Trash.")
        case .customQuarantine:
            print("Duplicate cleanup destination is now the custom quarantine directory:")
            print(settings.duplicateCleanupDestination.path ?? "")
        }
    }

    private enum WorkflowMode {
        case scan
        case archiveCoverage
        case plan
        case duplicateReview
        case organizePlan
        case archivePlan
        case organize
        case quarantine
    }

    private static func runScan(_ arguments: [String], mode: WorkflowMode) async throws {
        let invocationStart = ProcessInfo.processInfo.systemUptime
        var catalogURL = PhotoArchivePaths.defaultCatalogURL
        var outputOptions = JSONOutputOptions()
        var summaryOnly = false
        var computeExactDuplicates = true
        var reuseMetadataCache = true
        var reuseExactHashCache = true
        var forceFreshScan = false
        var eventGapHours = 6.0
        var maxConcurrency = min(max(ProcessInfo.processInfo.activeProcessorCount, 1), 8)
        var showProgress = true
        var singletonLeafOnly = false
        var preserveNameIfDateUntrusted = false
        var quarantineTargetURL: URL?
        var archiveDestinationURL: URL?
        var archivePlanOutputURL: URL?
        var duplicateReviewOutputURL: URL?
        var duplicateReviewCandidateRoot: String?
        var duplicateReviewRefresh = false
        var duplicateReviewPreferenceOnly = false
        var approvedQuarantineItemIDs = Set<String>()
        var forceSystemTrash = false
        var applyMutation = false
        var roots: [ScanRoot] = []

        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--catalog":
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--summary":
                summaryOnly = true
            case "--no-exact-duplicates":
                computeExactDuplicates = false
            case "--fresh":
                forceFreshScan = true
                reuseMetadataCache = false
                reuseExactHashCache = false
            case "--event-gap-hours":
                let raw = try value(after: argument, at: &index, in: arguments)
                guard let value = Double(raw), value > 0 else {
                    throw CLIError("--event-gap-hours must be a positive number.")
                }
                eventGapHours = value
            case "--jobs":
                let raw = try value(after: argument, at: &index, in: arguments)
                guard let value = Int(raw), value > 0, value <= 64 else {
                    throw CLIError("--jobs must be between 1 and 64.")
                }
                maxConcurrency = value
            case "--no-progress":
                showProgress = false
            case "--singleton-leaf-only":
                guard mode == .organize || mode == .organizePlan else {
                    throw CLIError("--singleton-leaf-only is only valid with organize or organize-plan.")
                }
                singletonLeafOnly = true
            case "--preserve-name-if-date-untrusted":
                guard mode == .organize || mode == .organizePlan else {
                    throw CLIError("--preserve-name-if-date-untrusted is only valid with organize or organize-plan.")
                }
                preserveNameIfDateUntrusted = true
            case "--to":
                guard mode == .quarantine || mode == .archivePlan else {
                    throw CLIError("--to is only valid with quarantine or archive-plan.")
                }
                let url = fileURL(try value(after: argument, at: &index, in: arguments))
                if mode == .archivePlan { archiveDestinationURL = url }
                else { quarantineTargetURL = url }
            case "--trash":
                guard mode == .quarantine else {
                    throw CLIError("--trash is only valid with quarantine.")
                }
                forceSystemTrash = true
            case "--output":
                guard mode == .archivePlan || mode == .duplicateReview else {
                    throw CLIError("--output is only valid with archive-plan or duplicate-review.")
                }
                let url = fileURL(try value(after: argument, at: &index, in: arguments))
                if mode == .archivePlan { archivePlanOutputURL = url }
                else { duplicateReviewOutputURL = url }
            case "--candidate-root":
                guard mode == .duplicateReview else {
                    throw CLIError("--candidate-root is only valid with duplicate-review.")
                }
                duplicateReviewCandidateRoot = try value(after: argument, at: &index, in: arguments)
            case "--refresh":
                guard mode == .duplicateReview else {
                    throw CLIError("--refresh is only valid with duplicate-review.")
                }
                duplicateReviewRefresh = true
            case "--preference-only":
                guard mode == .duplicateReview else {
                    throw CLIError("--preference-only is only valid with duplicate-review.")
                }
                duplicateReviewPreferenceOnly = true
            case "--approve-item":
                guard mode == .quarantine else {
                    throw CLIError("--approve-item is only valid with quarantine.")
                }
                approvedQuarantineItemIDs.insert(
                    try value(after: argument, at: &index, in: arguments)
                )
            case "--apply":
                guard mode == .quarantine || mode == .organize else {
                    throw CLIError("--apply is only valid with the quarantine or organize command.")
                }
                applyMutation = true
            case "--inbox":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(url: fileURL(path), kind: .inbox))
            case "--local":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(
                    url: fileURL(path),
                    kind: .inbox,
                    provenance: .localLibrary
                ))
            case "--apple":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(
                    url: fileURL(path),
                    kind: .importSource,
                    provenance: .appleDirect
                ))
            case "--takeout":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(
                    url: fileURL(path),
                    kind: .importSource,
                    provenance: .googleTakeout
                ))
            case "--google-web":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(
                    url: fileURL(path),
                    kind: .importSource,
                    provenance: .googleWeb
                ))
            case "--archive":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(url: fileURL(path), kind: .archive))
            case "--import":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(url: fileURL(path), kind: .importSource))
            case "--reference":
                let path = try value(after: argument, at: &index, in: arguments)
                roots.append(ScanRoot(url: fileURL(path), kind: .reference))
            case "--help", "-h":
                let command: String
                switch mode {
                case .scan: command = "scan"
                case .archiveCoverage: command = "archive-coverage"
                case .plan: command = "plan"
                case .duplicateReview: command = "duplicate-review"
                case .organizePlan: command = "organize-plan"
                case .archivePlan: command = "archive-plan"
                case .organize: command = "organize"
                case .quarantine: command = "quarantine"
                }
                printScanHelp(command: command)
                return
            default:
                if argument.hasPrefix("-") {
                    throw CLIError(detail: "Unknown scan option: \(argument)")
                }
                roots.append(ScanRoot(url: fileURL(argument), kind: .inbox))
            }
            index += 1
        }

        if mode == .duplicateReview && !duplicateReviewRefresh && !roots.isEmpty {
            throw CLIError(
                """
                duplicate-review uses the latest reusable active-root catalog snapshot by default. \
                Remove ROOT arguments, or add --refresh to perform a fresh scan.
                """
            )
        }
        if mode == .duplicateReview && !duplicateReviewRefresh && forceFreshScan {
            throw CLIError("duplicate-review --fresh requires --refresh because cached review does not scan media.")
        }
        if mode == .duplicateReview && duplicateReviewRefresh && roots.isEmpty {
            roots = try RootRegistry.list(catalogURL: catalogURL)
                .filter { $0.state == .active }
                .map {
                    ScanRoot(
                        url: fileURL($0.canonicalPath),
                        kind: $0.kind,
                        provenance: $0.provenance
                    )
                }
        }
        if mode != .duplicateReview || duplicateReviewRefresh {
            guard !roots.isEmpty else {
                throw CLIError("No source roots were supplied. Run 'photoarchive scan --help'.")
            }
        }
        if preserveNameIfDateUntrusted && !singletonLeafOnly {
            throw CLIError("--preserve-name-if-date-untrusted requires --singleton-leaf-only.")
        }
        if mode == .archiveCoverage && roots.count < 2 {
            throw CLIError("archive-coverage requires at least two roots to compare.")
        }
        if mode == .archiveCoverage && !computeExactDuplicates {
            throw CLIError("archive-coverage requires exact duplicate comparison.")
        }
        try outputOptions.validate()
        if summaryOnly && (outputOptions.mode != .agentJSON ||
            ![.scan, .plan, .archivePlan, .organizePlan].contains(mode)) {
            throw CLIError("--summary requires --agent-json and scan, plan, archive-plan, or organize-plan.")
        }
        if mode == .quarantine && forceSystemTrash && quarantineTargetURL != nil {
            throw CLIError("Use either --trash or --to PATH, not both.")
        }

        if mode == .duplicateReview && !duplicateReviewRefresh {
            guard computeExactDuplicates else {
                throw CLIError("duplicate-review requires exact duplicate comparison.")
            }
            guard let duplicateReviewOutputURL else {
                throw CLIError("duplicate-review requires --output PATH.")
            }
            let scanner = try ArchiveScanner(catalogURL: catalogURL)
            guard let report = try scanner.latestReusableActiveRootsDuplicateReviewScanReport() else {
                throw CLIError(
                    """
                    No reusable complete scan snapshot matches the currently active roots. \
                    Run duplicate-review with --refresh once to refresh the catalog.
                    """
                )
            }
            let plan = ReconciliationPlanner.makePlan(from: report)
            let review = try DuplicateReviewWorkspace.create(
                report: report,
                plan: plan,
                outputURL: duplicateReviewOutputURL,
                candidateRootTarget: duplicateReviewCandidateRoot,
                preferenceOnly: duplicateReviewPreferenceOnly
            )
            if outputOptions.mode == .agentJSON {
                try printJSON(AgentSafeDuplicateReviewWorkspaceReport(report: review))
            } else if outputOptions.mode == .json {
                try printJSON(review)
            } else {
                print("Created local Finder review workspace from the latest reusable catalog snapshot: \(review.workspacePath)")
                print("Review groups: \(review.itemCount)")
                print("Current / stale / offline: \(review.currentItemCount) / \(review.staleItemCount) / \(review.offlineItemCount)")
                print("Keeper links: \(review.keeperLinkCount)")
                print("Candidate links: \(review.candidateLinkCount)")
                print("Original media files were not modified. STALE groups need --refresh; OFFLINE groups need the root reconnected first.")
            }
            return
        }

        let progressRenderer = ScanProgressRenderer(enabled: showProgress)
        defer { progressRenderer.finish() }
        let progressHandler: ScanProgressHandler?
        if showProgress {
            progressHandler = { progress in
                progressRenderer.render(progress)
            }
        } else {
            progressHandler = nil
        }
        let scanner = try ArchiveScanner(catalogURL: catalogURL)
        let report = try await scanner.scan(
            roots: roots,
            options: ScanOptions(
                computeExactDuplicates: computeExactDuplicates,
                computeArchiveIntegrityPreconditions: mode == .archivePlan,
                reuseMetadataCache: reuseMetadataCache,
                reuseExactHashCache: reuseExactHashCache,
                eventGap: eventGapHours * 60 * 60,
                maxConcurrentProbes: maxConcurrency,
                progressHandler: progressHandler
            )
        )

        if mode == .archiveCoverage {
            let coverage = ArchiveCoverageBuilder.makeReport(from: report)
            try outputOptions.write(
                json: { try printJSON(coverage) },
                agentJSON: { try printJSON(AgentSafeArchiveCoverageReport(report: coverage)) },
                text: { printArchiveCoverageReport(coverage) }
            )
            return
        }

        if mode == .plan {
            let plan = ReconciliationPlanner.makePlan(from: report)
            if summaryOnly {
                try printJSON(AgentSummary(command: "plan", summary: plan.summary,
                    reasonCounts: Self.countCodes(plan.items.map { $0.reason.rawValue }), startedAt: invocationStart))
                return
            }
            try outputOptions.write(
                json: { try printJSON(plan) },
                agentJSON: { try printJSON(AgentSafeReconciliationPlan(plan: plan)) },
                text: { printReconciliationPlan(plan) }
            )
            return
        }

        if mode == .duplicateReview {
            guard computeExactDuplicates else {
                throw CLIError("duplicate-review requires exact duplicate comparison.")
            }
            guard let duplicateReviewOutputURL else {
                throw CLIError("duplicate-review requires --output PATH.")
            }
            let plan = ReconciliationPlanner.makePlan(from: report)
            let review = try DuplicateReviewWorkspace.create(
                report: report,
                plan: plan,
                outputURL: duplicateReviewOutputURL,
                candidateRootTarget: duplicateReviewCandidateRoot,
                preferenceOnly: duplicateReviewPreferenceOnly
            )
            if outputOptions.mode == .agentJSON {
                try printJSON(AgentSafeDuplicateReviewWorkspaceReport(report: review))
            } else if outputOptions.mode == .json {
                try printJSON(review)
            } else {
                print("Created local Finder review workspace: \(review.workspacePath)")
                print("Review groups: \(review.itemCount)")
                print("Current / stale / offline: \(review.currentItemCount) / \(review.staleItemCount) / \(review.offlineItemCount)")
                print("Keeper links: \(review.keeperLinkCount)")
                print("Candidate links: \(review.candidateLinkCount)")
                print("Original media files were not modified.")
            }
            return
        }

        if mode == .organizePlan {
            var basePlan = OrganizationPlanner.makePlan(from: report)
            if preserveNameIfDateUntrusted {
                basePlan = OrganizationPlanner.preserveNameForUntrustedStandaloneCandidates(
                    from: basePlan,
                    report: report
                )
            }
            let plan = singletonLeafOnly
                ? OrganizationPlanner.cleanSingletonLeafPlan(from: basePlan, report: report)
                : basePlan
            if summaryOnly {
                try printJSON(AgentSummary(command: "organize-plan", summary: plan.summary,
                    reasonCounts: Self.countCodes(plan.items.map { $0.reason.rawValue }), startedAt: invocationStart))
                return
            }
            try outputOptions.write(
                json: { try printJSON(plan) },
                agentJSON: { try printJSON(AgentSafeOrganizationPlan(plan: plan)) },
                text: { printOrganizationPlan(plan) }
            )
            return
        }

        if mode == .archivePlan {
            guard computeExactDuplicates else {
                throw CLIError("archive-plan requires exact duplicate comparison.")
            }
            guard let archiveDestinationURL else {
                throw CLIError("archive-plan requires --to PATH.")
            }
            guard let archivePlanOutputURL else {
                throw CLIError("archive-plan requires --output PATH.")
            }
            let plan = try scanner.makeArchivePlan(
                from: report,
                destinationURL: archiveDestinationURL
            )
            try ArchivePlanStore.write(plan, to: archivePlanOutputURL)
            if summaryOnly {
                try printJSON(AgentSummary(command: "archive-plan", summary: plan.summary,
                    reasonCounts: Self.countCodes(plan.items.map { $0.reason.rawValue }), startedAt: invocationStart))
                return
            }
            try outputOptions.write(
                json: { try printJSON(plan) },
                agentJSON: { try printJSON(AgentSafeArchivePlan(plan: plan)) },
                text: { printArchivePlan(plan, outputURL: archivePlanOutputURL) }
            )
            return
        }

        if mode == .organize {
            var basePlan = OrganizationPlanner.makePlan(from: report)
            if preserveNameIfDateUntrusted {
                basePlan = OrganizationPlanner.preserveNameForUntrustedStandaloneCandidates(
                    from: basePlan,
                    report: report
                )
            }
            let plan = singletonLeafOnly
                ? OrganizationPlanner.cleanSingletonLeafPlan(from: basePlan, report: report)
                : basePlan
            let applyReport = applyMutation
                ? try OrganizationExecutor.apply(
                    report: report,
                    plan: plan,
                    commitCatalog: { try scanner.commitAppliedOrganizationPlan(plan) }
                )
                : try OrganizationExecutor.preflight(report: report, plan: plan)
            try outputOptions.write(
                json: { try printJSON(applyReport) },
                agentJSON: { try printJSON(AgentSafeOrganizationApplyReport(report: applyReport)) },
                text: { printOrganizationApplyReport(applyReport) }
            )
            return
        }

        if mode == .quarantine {
            guard computeExactDuplicates else {
                throw CLIError("quarantine requires exact duplicate comparison.")
            }
            let plan = ReconciliationPlanner.makePlan(from: report)
            let destination: DuplicateCleanupDestination
            if forceSystemTrash {
                destination = .systemTrash
            } else if let quarantineTargetURL {
                destination = .customQuarantine(quarantineTargetURL)
            } else {
                destination = try PhotoArchiveSettingsStore.resolvedDestination(
                    PhotoArchiveSettingsStore.load().duplicateCleanupDestination
                )
            }
            let cleanupReport: DuplicateCleanupReport
            if applyMutation {
                cleanupReport = try DuplicateCleanupExecutor.apply(
                    report: report,
                    plan: plan,
                    destination: destination,
                    approvedPreferenceItemIDs: approvedQuarantineItemIDs
                )
            } else {
                cleanupReport = try DuplicateCleanupExecutor.preflight(
                    report: report,
                    plan: plan,
                    destination: destination,
                    approvedPreferenceItemIDs: approvedQuarantineItemIDs
                )
            }

            try outputOptions.write(
                json: { try printJSON(cleanupReport) },
                agentJSON: { try printJSON(AgentSafeDuplicateCleanupReport(report: cleanupReport)) },
                text: { printDuplicateCleanupReport(cleanupReport) }
            )
            return
        }

        if summaryOnly {
            try printJSON(AgentSummary(command: "scan", summary: report.summary,
                reasonCounts: ScanObservation.countWarnings(report.warnings), startedAt: invocationStart))
        } else if outputOptions.mode == .agentJSON {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(AgentSafeScanReport(report: report))
            print(String(decoding: data, as: UTF8.self))
        } else if outputOptions.mode == .json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(report)
            print(String(decoding: data, as: UTF8.self))
        } else {
            printHumanReport(report)
        }
    }

    private struct AgentSummary<Summary: Encodable>: Encodable {
        let schemaVersion = 1
        let privacyMode = "agent_safe"
        let command: String
        let summary: Summary
        let reasonCounts: [String: Int]
        let durationMilliseconds: Int
        let peakProcessRSSMiB: Int?
        let mediaFilesModified = false

        init(command: String, summary: Summary, reasonCounts: [String: Int], startedAt: TimeInterval) {
            self.command = command
            self.summary = summary
            self.reasonCounts = reasonCounts
            durationMilliseconds = Int((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
            var usage = rusage()
            peakProcessRSSMiB = getrusage(RUSAGE_SELF, &usage) == 0
                ? Int((Double(usage.ru_maxrss) / 1_048_576).rounded(.up)) : nil
        }
    }

    private static func countCodes(_ codes: [String]) -> [String: Int] {
        var counts: [String: Int] = [:]
        for code in codes { counts[code, default: 0] += 1 }
        return counts
    }

    private static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        print(String(decoding: data, as: UTF8.self))
    }

    private static func runReviewDecisions(_ arguments: [String]) throws {
        var outputOptions = JSONOutputOptions()
        for argument in arguments {
            switch argument {
            case "--json", "--agent-json": outputOptions.consume(argument)
            case "--help", "-h":
                print(
                    """
                    Usage:
                      photoarchive review-decisions [--json|--agent-json]

                    Reads the latest GUI-submitted duplicate review decisions. The stored bundle
                    contains only opaque session/item/subject/resource IDs and timestamps; it does
                    not contain filenames or paths. This command never modifies media.
                    """
                )
                return
            default:
                throw CLIError(detail: "Unknown review-decisions option: \(argument)")
            }
        }
        try outputOptions.validate()

        guard let bundle = try DuplicateReviewDecisionStore.load() else {
            if outputOptions.mode != .text {
                print("{\n  \"submitted\" : false\n}")
            } else {
                print("No submitted duplicate-review decisions.")
            }
            return
        }

        if outputOptions.mode != .text {
            try printJSON(bundle)
        } else {
            let cleanupResourceCount = bundle.decisions.reduce(0) { $0 + $1.cleanupResourceIDs.count }
            print("PhotoArchiveKit submitted duplicate-review decisions")
            print("Session: \(bundle.sessionID)")
            print("Reviewed groups: \(bundle.decisions.count)")
            print("Selected cleanup resources: \(cleanupResourceCount)")
            print("No media files were modified.")
        }
    }

    private static func printReconciliationPlan(_ plan: ReconciliationPlan) {
        print("PhotoArchiveKit read-only reconciliation plan")
        print("Policy: \(plan.policy)")
        print("Session: \(plan.sessionID)")
        print("Automatic redundant resources: \(plan.summary.automaticRedundantResourceCount)")
        print("Review resources: \(plan.summary.reviewResourceCount)")
        print("Automatic items: \(plan.summary.automaticItemCount)")
        print("Review items: \(plan.summary.reviewItemCount)")
        print("")

        for item in plan.items.prefix(80) {
            print("[\(item.itemID)] \(item.decision.rawValue) \(item.kind.rawValue)")
            print("  subject: \(item.subjectID)")
            print("  reason: \(item.reason.rawValue)")
            if let preferredRootID = item.preferredRootID {
                print("  preferred root: \(preferredRootID)")
            }
            for resource in item.candidateResources.prefix(12) {
                print("  candidate: \(resource.rootLabel)/\(resource.relativePath) [\(resource.role.rawValue)]")
            }
            if item.candidateResources.count > 12 {
                print("  ... \(item.candidateResources.count - 12) more candidate resources")
            }
        }
        if plan.items.count > 80 {
            print("... \(plan.items.count - 80) more items; use --json locally or --agent-json for an AI agent")
        }
        print("")
        print("No media files were modified.")
    }

    private static func printOrganizationPlan(_ plan: OrganizationPlan) {
        print("PhotoArchiveKit read-only organization plan")
        print("Policy: \(plan.policy)")
        print("Session: \(plan.sessionID)")
        print("Automatic items: \(plan.summary.automaticItemCount)")
        print("Automatic resources: \(plan.summary.automaticResourceCount)")
        print("Review items: \(plan.summary.reviewItemCount)")
        print("Review resources: \(plan.summary.reviewResourceCount)")
        print("")
        for item in plan.items.prefix(80) {
            print("[\(item.itemID)] \(item.decision.rawValue) \(item.kind.rawValue) \(item.reason.rawValue)")
            for move in item.moves.prefix(4) {
                print("  \(move.sourceRelativePath) -> \(move.destinationRelativePath) [\(move.role.rawValue)]")
            }
        }
        if plan.items.count > 80 {
            print("... \(plan.items.count - 80) more items; use --json locally or --agent-json for an AI agent")
        }
        print("")
        print("No media files were modified.")
    }

    private static func printArchivePlan(_ plan: ArchivePlan, outputURL: URL) {
        print("PhotoArchiveKit immutable archive plan")
        print("Plan: \(plan.planID)")
        print("Policy: \(plan.policy)")
        print("Automatic items: \(plan.summary.automaticItemCount)")
        print("Automatic resources: \(plan.summary.automaticResourceCount)")
        print("Review items: \(plan.summary.reviewItemCount)")
        print("Review resources: \(plan.summary.reviewResourceCount)")
        print("Plan file: \(outputURL.path)")
        print("")
        print("The plan file is local-private: it contains source/destination paths, exact byte sizes, and expected SHA-256 preconditions.")
        print("No media files were modified.")
    }

    private static func printArchiveCopyReport(_ report: ArchiveCopyReport) {
        print(report.dryRun ? "PhotoArchiveKit archive copy dry run" : "PhotoArchiveKit archive copy")
        print("Plan: \(report.planID)")
        print("Automatic items: \(report.automaticItemCount)")
        print("Automatic resources: \(report.automaticResourceCount)")
        print("Review items skipped: \(report.reviewItemCount)")
        print("Already final: \(report.alreadyFinalResourceCount)")
        print("Verified staging: \(report.stagedResourceCount)")
        print("Copy required: \(report.copyRequiredResourceCount)")
        print("Catalog committed: \(report.catalogCommitted)")
        print("Portable snapshot written: \(report.snapshotWritten)")
        print("Manifest: \(report.manifestPath)")
        print("Snapshot: \(report.snapshotPath)")
        print("")
        if report.dryRun {
            print("No archive media files were created. Re-run with --apply only after reviewing this preflight.")
        } else if report.filesModified {
            print("AUTO resources were copied and byte-verified; source media was not moved or deleted.")
        } else {
            print("The recorded archive copy was already complete and verified; no files changed.")
        }
    }

    private static func printArchiveRootInventoryReport(_ report: ArchiveRootInventoryReport) {
        print(report.snapshotWritten
            ? "PhotoArchiveKit archive root indexed and portable inventory written"
            : "PhotoArchiveKit archive root indexed")
        print("Root: \(report.rootID)")
        print("Resources: \(report.resourceCount)")
        print("Media resources: \(report.mediaResourceCount)")
        print("Folders represented: \(report.folderCount)")
        print("Exact hashes available: \(report.exactHashResourceCount)")
        print("Exact hashes reused from cache: \(report.reusedExactHashCount)")
        print("Portable inventory: \(report.inventoryPath)")
        print("")
        if report.snapshotWritten {
            print("Only the hidden portable inventory was written to the archive root; media files were not moved, renamed, or deleted.")
        } else {
            print("No files were written to the archive root. Re-run with --apply to write the portable inventory after reviewing the index.")
        }
    }

    private static func printArchiveCoverageReport(_ report: ArchiveCoverageReport) {
        print("PhotoArchiveKit archive coverage")
        print("Session: \(report.sessionID)")
        print("Media files modified: \(report.filesModified)")
        print("")

        for root in report.roots {
            print("[\(root.rootID)] \(root.label)")
            print("  media resources: \(root.mediaResourceCount)")
            print("  exact-covered elsewhere: \(root.exactCoveredElsewhereResourceCount)")
            print("  exact-unique to this root: \(root.exactUniqueToRootResourceCount)")
            print("  Live Photo occurrences: \(root.livePhotos.occurrenceCount)")
            print("    complete elsewhere: \(root.livePhotos.completeElsewhere)")
            print("    split/ambiguous elsewhere: \(root.livePhotos.splitOrAmbiguousElsewhere)")
            print("    still only elsewhere: \(root.livePhotos.stillOnlyElsewhere)")
            print("    video only elsewhere: \(root.livePhotos.videoOnlyElsewhere)")
            print("    no counterpart elsewhere: \(root.livePhotos.noCounterpart)")
            for peer in root.exactPeers {
                print("  exact peer \(peer.peerRootID): \(peer.sharedExactGroupCount) groups, \(peer.coveredResourceCount) local resources covered")
            }
            print("")
        }

        if !report.pairwiseExact.isEmpty {
            print("Pairwise exact overlap:")
            for pair in report.pairwiseExact {
                print("  \(pair.leftRootID) <-> \(pair.rightRootID): \(pair.sharedExactGroupCount) groups")
            }
            print("")
        }

        if !report.notices.isEmpty {
            print("Notices:")
            for notice in report.notices.prefix(30) {
                let location = notice.relativePath.map { " [\($0)]" } ?? ""
                print("  \(notice.code)\(location): \(notice.message)")
            }
            if report.notices.count > 30 {
                print("  ... \(report.notices.count - 30) more; use --json for the full report")
            }
        }
    }

    private static func printOrganizationApplyReport(_ report: OrganizationApplyReport) {
        print(report.dryRun ? "PhotoArchiveKit organization dry run" : "PhotoArchiveKit organization applied")
        print("Session: \(report.sessionID)")
        print("Items: \(report.itemCount)")
        print("Resources: \(report.resourceCount)")
        if let manifestPath = report.manifestPath {
            print("Manifest: \(manifestPath)")
        }
        print("")
        if report.dryRun {
            print("No media files were modified. A stable root marker is required before this dry run can succeed.")
        } else {
            print("Only automatic organization items were moved. Review items and custom filenames were untouched.")
        }
    }

    private static func printEmptyDirectoryCleanupReport(_ report: EmptyDirectoryCleanupReport) {
        print(report.dryRun ? "PhotoArchiveKit empty-directory cleanup dry run" : "PhotoArchiveKit empty-directory cleanup applied")
        print("Session: \(report.sessionID)")
        print("Directories: \(report.directoryCount)")
        if let cleanupManifestPath = report.cleanupManifestPath {
            print("Cleanup manifest: \(cleanupManifestPath)")
        }
        print("")
        if report.dryRun {
            print("No directories were removed. Re-run with --apply only after reviewing this preflight.")
        } else if report.filesModified {
            print("Only empty directories derived from the completed organization manifest were removed.")
        } else {
            print("No removable empty directories remained.")
        }
    }

    private static func printQuarantineRestoreReport(_ report: QuarantineRestoreReport) {
        print(report.dryRun ? "PhotoArchiveKit quarantine restore dry run" : "PhotoArchiveKit quarantine restored")
        print("Session: \(report.sessionID)")
        print("Items: \(report.itemCount)")
        print("Resources: \(report.resourceCount)")
        print("Bytes: \(report.totalBytes)")
        print("Manifest: \(report.manifestPath)")
        if let restoreStatePath = report.restoreStatePath {
            print("Restore state: \(restoreStatePath)")
        }
        print("")
        if report.dryRun {
            print("No files were modified. Re-run with --apply only after reviewing this restore preflight.")
        } else {
            print("Quarantined resources were restored to their recorded source locations.")
        }
    }

    private static func printDuplicateCleanupReport(_ report: DuplicateCleanupReport) {
        print(report.dryRun ? "PhotoArchiveKit duplicate cleanup dry run" : "PhotoArchiveKit duplicate cleanup applied")
        print("Session: \(report.sessionID)")
        switch report.destinationKind {
        case .systemTrash:
            print("Destination: macOS Trash")
        case .customQuarantine:
            print("Destination: custom quarantine")
            if let targetPath = report.targetPath {
                print("Target: \(targetPath)")
            }
        }
        print("Items: \(report.itemCount)")
        print("Resources: \(report.resourceCount)")
        print("Bytes: \(report.totalBytes)")
        print("Empty source directories removed: \(report.removedEmptyDirectoryCount)")
        if let manifestPath = report.manifestPath {
            print("Manifest: \(manifestPath)")
        }
        print("")
        if report.dryRun {
            print("No media files were modified. Re-run with --apply only after reviewing this dry run.")
        } else {
            print("Only automatic exact-duplicate candidates were moved. Review candidates were untouched.")
            if report.destinationKind == .systemTrash {
                print("The moved items are in the macOS Trash and can be restored with Finder while they remain there.")
            }
        }
    }

    private static func printCatalogSnapshotReport(_ report: CatalogSnapshotReport) {
        switch report.operation {
        case .export:
            print("PhotoArchiveKit portable catalog snapshot exported")
        case .restore:
            print(report.dryRun
                ? "PhotoArchiveKit catalog restore dry run"
                : "PhotoArchiveKit catalog snapshot restored")
        }
        print("Records: \(report.recordCount)")
        print("Roots: \(report.rootCount)")
        print("Resources: \(report.resourceCount)")
        print("Logical assets: \(report.assetCount)")
        print("Collections: \(report.collectionCount)")
        if report.operation == .restore {
            print("Unbound roots: \(report.unboundRootCount)")
        }
        print("Snapshot: \(report.snapshotPath)")
        print("Catalog: \(report.catalogPath)")
        print("")
        if report.operation == .export {
            print("The JSONL snapshot omits absolute root paths, raw hashes, Live Photo fingerprints, filesystem IDs, capture timestamps, provider object IDs, and generated scan/event caches.")
            print("It remains local-private because portable restore records include relative paths, original filenames, and collection labels. Do not treat it as agent-safe or share-safe data.")
        } else if report.dryRun {
            print("No catalog was created. Re-run with --apply after reviewing root bindings.")
        } else {
            print("A new catalog was created from the portable semantic snapshot. Existing catalogs are never overwritten by restore.")
        }
        print("No media files were modified.")
    }

    private static func printHumanReport(_ report: ScanReport) {
        print("PhotoArchiveKit read-only scan")
        print("Session: \(report.sessionID)")
        print("Catalog: \(report.catalogPath)")
        print("")
        print("Resources: \(report.summary.resourceCount)")
        print("Logical assets: \(report.summary.logicalAssetCount)")
        print("Live Photo assets: \(report.summary.livePhotoAssetCount)")
        print("Exact duplicate groups: \(report.summary.exactDuplicateGroupCount)")
        print("Metadata reused from cache: \(report.summary.reusedMetadataCount)")
        print("Exact hashes reused from cache: \(report.summary.reusedExactHashCount)")
        print("Automatic event suggestions: \(report.summary.eventSuggestionCount)")
        print("Notices: \(report.notices.count)")
        print("Warnings: \(report.summary.warningCount)")
        print("")

        for root in report.roots {
            print("[\(root.label)]")
            print("  kind: \(root.kind.rawValue)")
            print("  provenance: \(root.provenance.rawValue)")
            print("  media files: \(root.mediaFileCount)")
            print("  complete Live Photos: \(root.completeLivePhotos)")
            print("  unpaired Live still resources: \(root.stillOnlyLiveResources)")
            print("  unpaired Live video resources: \(root.videoOnlyLiveResources)")
            print("  standalone images/videos: \(root.standaloneImages)/\(root.standaloneVideos)")
            print("  sidecars: \(root.sidecars)")
            if root.sidecars > 0 {
                print("    recognized/unrecognized: \(root.recognizedSidecars)/\(root.unrecognizedSidecars)")
            }
            print("")
        }

        if !report.exactDuplicateGroups.isEmpty {
            print("Exact duplicate resource groups:")
            for group in report.exactDuplicateGroups.prefix(20) {
                print("  \(group.groupID)  \(group.byteSize) bytes  (\(group.members.count) copies)")
                for member in group.members.prefix(12) {
                    print("    \(member.rootLabel)/\(member.relativePath) [\(member.role.rawValue)]")
                }
                if group.members.count > 12 {
                    print("    ... \(group.members.count - 12) more copies")
                }
            }
            if report.exactDuplicateGroups.count > 20 {
                print("  ... \(report.exactDuplicateGroups.count - 20) more groups; use --json for the full report")
            }
            print("")
        }

        if !report.eventSuggestions.isEmpty {
            print("Suggested event folders:")
            for event in report.eventSuggestions.prefix(20) {
                print("  \(event.eventID)  \(event.suggestedFolderName)  (\(event.assetIDs.count) assets)")
            }
            if report.eventSuggestions.count > 20 {
                print("  ... \(report.eventSuggestions.count - 20) more; use --json for the full report")
            }
            print("")
        }

        if !report.notices.isEmpty {
            print("Notices:")
            for notice in report.notices.prefix(30) {
                let location = notice.relativePath.map { " [\($0)]" } ?? ""
                print("  \(notice.code)\(location): \(notice.message)")
            }
            if report.notices.count > 30 {
                print("  ... \(report.notices.count - 30) more; use --json for the full report")
            }
            print("")
        }

        if !report.warnings.isEmpty {
            print("Warnings:")
            for warning in report.warnings.prefix(30) {
                let location = warning.relativePath.map { " [\($0)]" } ?? ""
                print("  \(warning.code)\(location): \(warning.message)")
            }
            if report.warnings.count > 30 {
                print("  ... \(report.warnings.count - 30) more; use --json for the full report")
            }
            print("")
        }

        print("No media files were modified.")
    }

    private struct DoctorReport: Encodable {
        let schemaVersion = 1
        let privacyMode = "agent_safe"
        let version: String
        let macOS: String
        let optionalTools: [String: Bool]
        let scanDiagnostics: ScanDiagnostics
    }

    private static func runDoctor(_ arguments: [String]) throws {
        var outputOptions = JSONOutputOptions()
        var catalogURL = PhotoArchivePaths.defaultCatalogURL
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "--json", "--agent-json":
                outputOptions.consume(argument)
            case "--catalog":
                catalogURL = fileURL(try value(after: argument, at: &index, in: arguments))
            case "--help", "-h":
                print("Usage: photoarchive doctor [--catalog PATH] [--json|--agent-json]")
                return
            default:
                throw CLIError(detail: "Unknown doctor option: \(argument)")
            }
            index += 1
        }
        try outputOptions.validate()
        let tools = ["ffmpeg", "ffprobe", "exiftool"]
        let diagnostics = ScanDiagnostics.inspect(catalogURL: catalogURL)
        if outputOptions.mode != .text {
            try printJSON(DoctorReport(
                version: version, macOS: ProcessInfo.processInfo.operatingSystemVersionString,
                optionalTools: Dictionary(uniqueKeysWithValues: tools.map { ($0, executablePath($0) != nil) }),
                scanDiagnostics: diagnostics
            ))
            return
        }
        print("PhotoArchiveKit \(version)")
        print("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("Catalog: \(catalogURL.path)")
        print("Scan diagnostics: \(diagnostics.catalogState); use --agent-json for aggregate evidence.")
        print("")
        print("Required core dependencies:")
        print("  Apple AVFoundation/ImageIO/CryptoKit: available")
        print("  SQLite: linked by the Swift package")
        print("")
        print("Optional interoperability tools (not bundled):")
        for tool in tools {
            if let path = executablePath(tool) {
                print("  \(tool): \(path)")
            } else {
                print("  \(tool): not found")
            }
        }
    }

    private static func executablePath(_ name: String) -> String? {
        let environmentPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for directory in environmentPath.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory))
                .appendingPathComponent(name)
                .path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            .standardizedFileURL
    }

    private static func parseCatalogRootBinding(_ value: String) throws -> CatalogRootBinding {
        guard let separator = value.firstIndex(of: "="), separator != value.startIndex else {
            throw CLIError("--bind-root must use ROOT_ID=PATH.")
        }
        let rootID = String(value[..<separator])
        let path = String(value[value.index(after: separator)...])
        guard !path.isEmpty else {
            throw CLIError("--bind-root must use ROOT_ID=PATH.")
        }
        return CatalogRootBinding(rootID: rootID, url: fileURL(path))
    }

    private static func parseArchiveCopyRootBinding(_ value: String) throws -> ArchiveCopyRootBinding {
        guard let separator = value.firstIndex(of: "="), separator != value.startIndex else {
            throw CLIError("--bind-root must use ROOT_ID=PATH.")
        }
        let rootID = String(value[..<separator])
        let path = String(value[value.index(after: separator)...])
        guard !path.isEmpty else {
            throw CLIError("--bind-root must use ROOT_ID=PATH.")
        }
        return ArchiveCopyRootBinding(rootID: rootID, url: fileURL(path))
    }

    private static func value(
        after option: String,
        at index: inout Int,
        in arguments: [String]
    ) throws -> String {
        index += 1
        guard index < arguments.count else {
            throw CLIError(detail: "Missing value after \(option).")
        }
        return arguments[index]
    }

    private static func printHelp() {
        print(
            """
            PhotoArchiveKit \(version)

            A local-first, session-based photo archive scanner for macOS.

            Usage:
              photoarchive scan [options] ROOT...
              photoarchive archive-coverage [options] ROOT...
              photoarchive plan [options] ROOT...
              photoarchive duplicate-review --output PATH [--candidate-root ROOT_ID_OR_PATH] [--preference-only] [--refresh] [options] [ROOT...]
              photoarchive similar [options] [PATH ...]
              photoarchive review-decisions [--json|--agent-json]
              photoarchive organize-plan [options] ROOT...
              photoarchive archive-plan --to PATH --output PLAN [options] ROOT...
              photoarchive archive-copy [--apply] [--to PATH] [--bind-root ROOT_ID=PATH] PLAN
              photoarchive archive-index [--apply] [options] PATH
              photoarchive organize [--apply] [options] ROOT...
              photoarchive quarantine [--trash|--to PATH] [--apply] [options] ROOT...
              photoarchive restore-quarantine [--apply] [--catalog PATH] MANIFEST
              photoarchive cleanup-empty-dirs [--apply] [--catalog PATH] ORGANIZATION_MANIFEST
              photoarchive catalog export --output PATH [--catalog PATH]
              photoarchive catalog restore [--apply] --to PATH [--bind-root ROOT_ID=PATH] SNAPSHOT
              photoarchive root <list|add|role|enable|disable|remove|inspect|init> [options]
              photoarchive settings [show]
              photoarchive settings deletion-destination trash
              photoarchive settings deletion-destination quarantine PATH
              photoarchive doctor [--catalog PATH] [--json|--agent-json]
              photoarchive version

            Scan, archive-coverage, plan, and duplicate-review are media-read-only. duplicate-review writes only
            a local Finder workspace made of symbolic links and text metadata; original media is untouched.
            Duplicate cleanup also defaults to a verified dry run. Without an override it uses
            the saved deletion destination, which defaults to the macOS Trash. --to PATH uses a
            custom app-managed quarantine for that invocation. It never permanently deletes media.

            Run 'photoarchive scan --help', 'photoarchive archive-coverage --help', 'photoarchive plan --help',
            'photoarchive duplicate-review --help', 'photoarchive similar --help',
            'photoarchive review-decisions --help',
            'photoarchive organize-plan --help', 'photoarchive archive-plan --help',
            'photoarchive archive-copy --help',
            'photoarchive archive-index --help',
            'photoarchive organize --help',
            'photoarchive quarantine --help', 'photoarchive restore-quarantine --help',
            'photoarchive cleanup-empty-dirs --help', or 'photoarchive catalog --help'
            for options. Run 'photoarchive root --help' for folder management.
            """
        )
    }

    private static func printSettingsHelp() {
        print(
            """
            Usage:
              photoarchive settings [show]
              photoarchive settings deletion-destination trash
              photoarchive settings deletion-destination quarantine PATH

            Duplicate cleanup defaults to the macOS Trash. A custom quarantine directory may
            be configured when the user wants an app-managed temporary-trash location with a
            PhotoArchiveKit restore manifest. The directory must already exist.

            The saved value is local to this Mac. 'quarantine --trash' or 'quarantine --to PATH'
            can override it for one invocation without changing the saved setting.
            """
        )
    }

    private static func printArchiveCopyHelp() {
        print(
            """
            Usage:
              photoarchive archive-copy [options] PLAN

            Options:
              --catalog PATH             Override the SQLite catalog recorded by the plan
              --to PATH                  Rebind a moved archive destination with the same marker
              --bind-root ROOT_ID=PATH   Rebind a moved source root with the same marker; repeatable
              --apply                    Copy, verify, finalize, catalog, and snapshot; default is dry-run
              --json                     Print local diagnostic JSON including private state paths
              --agent-json               Print privacy-minimized counts/status without paths or hashes
              --help                     Show this help

            archive-copy accepts only AUTO items from an immutable archive plan. It verifies
            current catalog evidence, source root markers, source bytes, destination marker,
            destination/staging bytes, and Live Photo item completeness. Apply copies through
            .photoarchive staging, supports idempotent resume, then scans the verified archive
            destination into the catalog and writes a portable catalog snapshot. Source media
            is never deleted or moved.
            """
        )
    }

    private static func printArchiveIndexHelp() {
        print(
            """
            Usage:
              photoarchive archive-index [options] PATH

            Options:
              --catalog PATH   Local authoritative SQLite catalog
              --jobs NUMBER    Concurrent metadata probes, 1-64
              --fresh          Ignore metadata/hash caches and re-read every media resource
              --accept-changes Trust files whose bytes changed without a new modification date
              --no-progress    Disable scan progress output on stderr
              --apply          Write PATH/.photoarchive/inventory-v1.jsonl after indexing
              --json           Print local diagnostic JSON including the inventory path
              --agent-json     Print privacy-minimized counts/status without paths or hashes
              --help           Show this help

            archive-index treats PATH as a user-managed archive root. PATH must already have
            a stable .photoarchive-root marker. The scan recursively records existing folder
            hierarchy as user-authored collection semantics and computes exact hashes for all
            media resources. Unchanged files reuse the local SQLite hash cache; when present,
            the portable root inventory can also seed hashes after the drive is attached to a
            different computer. Cache evidence is only an accelerator: mutating workflows still
            perform fresh byte verification before acting. Use --fresh for a full periodic
            integrity pass that re-reads every media resource instead of trusting size/mtime.

            The command never moves, renames, or deletes media. Without --apply it also writes
            nothing to the archive root. --apply writes only the hidden portable inventory file.
            """
        )
    }

    private static func printCatalogHelp() {
        print(
            """
            Usage:
              photoarchive catalog export --output PATH [--catalog PATH] [--json|--agent-json]
              photoarchive catalog restore [--apply] --to PATH [--bind-root ROOT_ID=PATH] SNAPSHOT

            catalog export writes a versioned JSONL disaster-recovery snapshot of portable
            semantic state. It excludes absolute root paths, raw exact hashes, keyed Live
            Photo fingerprints, filesystem IDs, capture timestamps, provider object IDs,
            and generated scan/event caches. The snapshot is still local-private because it
            includes relative paths, original filenames, and collection labels required for
            restore. It is not an agent-safe/share-safe report.

            catalog restore validates the full snapshot by default and creates nothing.
            --apply creates a new SQLite catalog only; it refuses to overwrite an existing
            catalog. Repeated --bind-root ROOT_ID=PATH arguments reconnect unmarked roots to
            their current local directories. Roots with matching .photoarchive-root markers
            can be rebound by a later scan even when they are not explicitly bound here.
            """
        )
    }

    private static func printCatalogExportHelp() {
        print(
            """
            Usage:
              photoarchive catalog export --output PATH [options]

            Options:
              --catalog PATH   Source SQLite catalog (default: Application Support catalog)
              --output PATH    New JSONL snapshot path; existing files are never overwritten
              --json           Print local diagnostic JSON including snapshot/catalog paths
              --agent-json     Print only path-free snapshot counts/status
              --help           Show this help
            """
        )
    }

    private static func printCatalogRestoreHelp() {
        print(
            """
            Usage:
              photoarchive catalog restore [options] SNAPSHOT

            Options:
              --to PATH                  New SQLite catalog path (required)
              --bind-root ROOT_ID=PATH   Bind one snapshot root to a current local directory; repeatable
              --apply                    Create the restored catalog; default is dry-run
              --json                     Print local diagnostic JSON including local paths
              --agent-json               Print privacy-minimized counts/status without paths
              --help                     Show this help

            Restore never overwrites an existing catalog and never modifies media files.
            """
        )
    }

    private static func printCleanupEmptyDirectoriesHelp() {
        print(
            """
            Usage:
              photoarchive cleanup-empty-dirs [options] ORGANIZATION_MANIFEST

            Options:
              --catalog PATH   SQLite catalog containing resource location history
              --apply          Remove verified empty directories; default is dry-run
              --json           Print local diagnostic JSON, including directory paths
              --agent-json     Print privacy-minimized JSON without directory paths
              --help           Show this help

            Cleanup is intentionally narrow: it considers only source directories recorded
            by a completed organization manifest, confirms those source locations exist in
            local catalog history, requires the stable root marker, skips package/symlink
            boundaries, and removes only directories that are still literally empty when
            --apply runs. The registered root itself is never removed.
            """
        )
    }

    private static func printRestoreQuarantineHelp() {
        print(
            """
            Usage:
              photoarchive restore-quarantine [options] MANIFEST

            Options:
              --catalog PATH   SQLite catalog containing the original exact-file evidence
              --apply          Restore after full preflight; default is dry-run
              --json           Print local diagnostic JSON, including local manifest path
              --agent-json     Print privacy-minimized JSON without file paths or hashes
              --help           Show this help

            Restore accepts only a completed quarantine manifest. Before any move it verifies
            that every original source path is free, each quarantined resource is still a
            regular file of the expected size, and its fresh SHA-256 matches the original
            exact hash stored in the local catalog. Live Photo restore items must contain both
            still and paired-video roles. A failed apply rolls already restored resources back
            into quarantine. No permanent deletion is performed.
            """
        )
    }

    private static func printRootHelp() {
        print(
            """
            Usage:
              photoarchive root list [--all] [--json|--agent-json] [--catalog PATH]
              photoarchive root add [--json|--agent-json] [--role ROLE] [--kind KIND] [--provenance VALUE] [--catalog PATH] PATH
              photoarchive root role [--json|--agent-json] [--catalog PATH] ROOT_ID_OR_PATH ROLE
              photoarchive root enable [--json|--agent-json] [--catalog PATH] ROOT_ID_OR_PATH
              photoarchive root disable [--json|--agent-json] [--catalog PATH] ROOT_ID_OR_PATH
              photoarchive root remove [--json|--agent-json] [--catalog PATH] ROOT_ID_OR_PATH
              photoarchive root inspect [--json|--agent-json] PATH
              photoarchive root init [--json|--agent-json] [--apply] PATH

            Every root action supports --help. --json is for local diagnostics. --agent-json
            omits folder paths and labels. Marker inspection and initialization report only
            status and, when present, schema version in both JSON modes.

            ROLE is one of staging, primary_library, archive, import_source, reference. Roles are
            per registered root, not per device. Changing a role updates policy only; it never
            moves or deletes media. staging and primary_library both use the internal inbox kind,
            while the other roles map to their matching kind. provenance remains independent.

            root list shows the explicit library-location registry; --all also shows removed and
            history-only roots observed by older scans. add/enable/disable only change catalog
            registration state. remove prunes that root's current resource/hash/duplicate and
            source-folder collection evidence while retaining minimal root identity/history.
            None of these registry actions delete, move, or rename media files.

            root inspect reports whether PATH has a stable .photoarchive-root marker.
            root init is a dry run by default. --apply creates only the hidden marker file
            and never modifies media bytes. A later scan binds the marker to the catalog
            so the same root can be recognized after it is moved.
            """
        )
    }

    private static func printScanHelp(command: String) {
        let mutationOptions: String
        if command == "quarantine" {
            mutationOptions = "  --trash                    Override the saved destination and use the macOS Trash\n  --to PATH                  Override the saved destination with an existing quarantine directory\n  --approve-item ITEM_ID     Explicitly approve one preference-sensitive AUTO item; repeatable\n  --apply                    Move verified AUTO candidates; default is dry-run\n"
        } else if command == "archive-plan" {
            mutationOptions = "  --to PATH                  Existing marker-initialized archive destination (required)\n  --output PATH              New local-private immutable plan JSON path (required)\n"
        } else if command == "organize" {
            mutationOptions = "  --apply                    Rename/flatten verified AUTO organization items; default is dry-run\n  --singleton-leaf-only      Limit to clean nested folders containing exactly one planned logical asset\n  --preserve-name-if-date-untrusted\n                              With --singleton-leaf-only, flatten untrusted-date standalone camera files without renaming them\n"
        } else if command == "organize-plan" {
            mutationOptions = "  --singleton-leaf-only      Limit to clean nested folders containing exactly one planned logical asset\n  --preserve-name-if-date-untrusted\n                              With --singleton-leaf-only, propose flattening untrusted-date standalone camera files without renaming them\n"
        } else if command == "duplicate-review" {
            mutationOptions = "  --output PATH              New local-private Finder review workspace (required)\n  --candidate-root VALUE     Include only AUTO items whose candidate copies are all in this root ID/path\n  --preference-only          Hide strong automatic choices and show only preference-sensitive keeper choices\n  --refresh                  Incrementally rescan active registered roots (or supplied ROOTs) before review\n"
        } else {
            mutationOptions = ""
        }
        let operationNotes: String
        if command == "quarantine" {
            operationNotes = """
            quarantine never acts on REVIEW items. Before --apply it freshly re-hashes
            every candidate against a preferred exact counterpart. Preference-sensitive AUTO
            items remain excluded unless their current item ID is explicitly supplied with
            --approve-item after human review. Live Photo candidate
            sets are fully verified before any resource in that item is moved. The saved cleanup
            destination defaults to the macOS Trash. A custom quarantine destination writes a
            local restore manifest. After a successful move, only source directories that became
            literally empty because of those moved candidates are removed, never the registered root.
            """
        } else if command == "archive-plan" {
            operationNotes = """
            archive-plan is media-read-only but writes one immutable local-private plan file.
            It requires a stable marker on the destination. Automatic source representations
            also require stable source markers and are freshly verified with full SHA-256
            before their source/destination paths and byte preconditions are frozen in the plan.
            Review items are never given automatic copy authority.
            """
        } else if command == "organize" {
            operationNotes = """
            organize never changes custom filenames or REVIEW items. Apply requires a
            stable .photoarchive-root marker. Live Photo still+paired-video resources use
            one destination basename, and post-move filesystem identity/size is verified.
            A local restore manifest is written under Application Support.
            """
        } else if command == "archive-coverage" {
            operationNotes = """
            archive-coverage requires at least two registered roots and performs a current
            media-read-only scan before reporting current exact cross-root coverage. It also
            summarizes whether each Live Photo occurrence has a complete, partial, ambiguous,
            or missing counterpart on other roots. It never moves, renames, or deletes media.
            """
        } else if command == "duplicate-review" {
            operationNotes = """
            duplicate-review normally reuses the latest complete catalog snapshot whose roots
            still match the active root registry and whose session records that exact duplicate
            comparison was performed. Scans created with --no-exact-duplicates are
            not treated as zero-duplicate reviews; use --refresh
            to create current exact evidence. Before presenting an old decision, it cheaply
            checks current size, modification time, filesystem identity, and stable root marker
            identity where available. Changed groups are marked STALE; unavailable roots are OFFLINE.
            comparison.txt explains exact-byte evidence, original target size, metadata differences,
            and the keeper rationale. --preference-only hides strong automatic choices so manual
            review can focus on cases where the selected keeper is mostly a human preference.
            --refresh incrementally rescans the library, while --refresh --fresh forces metadata and
            exact-hash recomputation. Cached review is not mutation authority; quarantine must still
            freshly verify candidate bytes before moving anything.
            """
        } else {
            operationNotes = ""
        }
        print(
            """
            Usage:
              photoarchive \(command) [options] ROOT...

            Root options (repeatable):
              --inbox PATH       Register an Inbox root with unknown provenance
              --local PATH       Register a mixed local/iPhone-derived library root
              --apple PATH       Register a direct Apple/iPhone import root
              --takeout PATH     Register a Google Photos Takeout root
              --google-web PATH  Register a Google Photos web-download root
              --archive PATH     Register an archive root
              --import PATH      Register an import/export staging root
              --reference PATH   Register a read-only comparison root

            Nested roots are assigned to the most specific registered root. For example,
            --local ~/Pictures plus --takeout ~/Pictures/Takeout scans Takeout only once
            and preserves its Google Takeout provenance.

            Bare ROOT arguments are treated as Inbox roots.

            Other options:
              --catalog PATH             SQLite catalog path
              --json                     Print the full local diagnostic JSON report
              --agent-json               Print path-free, metadata-minimized JSON for AI agents
              --summary                  With --agent-json on scan/plan/archive-plan/organize-plan,
                                         omit item arrays and report counts only
              --no-exact-duplicates      Skip exact duplicate comparisons
              --fresh                    Ignore metadata/exact-hash caches for a complete rescan
              --event-gap-hours NUMBER   Start a new event after this gap (default: 6)
              --jobs NUMBER              Concurrent metadata probes, 1-64
              --no-progress              Disable scan progress output on stderr
            \(mutationOptions)  --help                     Show this help

            \(operationNotes)

            --json is for local human diagnostics and includes paths. AI agents should
            use --agent-json, which omits catalog/root/file paths, filenames, byte sizes,
            capture timestamps, folder suggestions, raw hashes, and Live Photo identifiers.
            """
        )
    }

    private static func writeStandardError(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}

private final class ScanProgressRenderer: @unchecked Sendable {
    private let enabled: Bool
    private let terminal: Bool
    private let lock = NSLock()
    private var lastStage: ScanProgressStage?
    private var lastPercentBucket = -1
    private var lastCompleted = -1
    private var lastEmission = Date.distantPast
    private var hasRenderedTTYLine = false

    init(enabled: Bool) {
        self.enabled = enabled
        self.terminal = isatty(STDERR_FILENO) == 1
    }

    func render(_ progress: ScanProgress) {
        guard enabled else { return }
        lock.lock()
        defer { lock.unlock() }

        let now = Date()
        let stageChanged = lastStage != progress.stage
        let completed = progress.totalUnitCount.map { progress.completedUnitCount >= $0 } ?? false
        let percent = progress.totalUnitCount.flatMap { total -> Int? in
            guard total > 0 else { return nil }
            return min(100, max(0, Int((Double(progress.completedUnitCount) / Double(total)) * 100.0)))
        }
        let percentBucket = percent.map { $0 / 5 } ?? -1

        let shouldEmit: Bool
        if terminal {
            shouldEmit = stageChanged || completed || now.timeIntervalSince(lastEmission) >= 0.10
        } else if progress.totalUnitCount == nil {
            shouldEmit = stageChanged || now.timeIntervalSince(lastEmission) >= 5.0
        } else {
            shouldEmit = stageChanged
                || completed
                || percentBucket != lastPercentBucket
                || now.timeIntervalSince(lastEmission) >= 10.0
        }
        guard shouldEmit, stageChanged || progress.completedUnitCount != lastCompleted else { return }

        let text = formatted(progress)
        if terminal {
            writeStandardError("\r\u{001B}[2K\(text)")
            hasRenderedTTYLine = true
        } else {
            writeStandardError("progress: \(text)\n")
        }
        lastStage = progress.stage
        lastPercentBucket = percentBucket
        lastCompleted = progress.completedUnitCount
        lastEmission = now
    }

    func finish() {
        guard enabled else { return }
        lock.lock()
        defer { lock.unlock() }
        if terminal, hasRenderedTTYLine {
            writeStandardError("\n")
            hasRenderedTTYLine = false
        }
    }

    private func formatted(_ progress: ScanProgress) -> String {
        let label: String
        switch progress.stage {
        case .enumerating: label = "Enumerating"
        case .metadata: label = "Reading metadata"
        case .hashingDuplicates: label = "Hashing duplicate candidates"
        case .hashingIntegrity: label = "Verifying archive hashes"
        case .cataloging: label = "Updating catalog"
        case .finalizing: label = "Finalizing"
        case .similarity: label = "Comparing appearance"
        }

        guard let total = progress.totalUnitCount else {
            return "\(label)  \(progress.completedUnitCount) found"
        }
        guard total > 0 else {
            return "\(label)  done"
        }
        let percent = min(100, max(0, Int(
            (Double(progress.completedUnitCount) / Double(total)) * 100.0
        )))
        return "\(label)  \(progress.completedUnitCount)/\(total)  \(percent)%"
    }

    private func writeStandardError(_ text: String) {
        FileHandle.standardError.write(Data(text.utf8))
    }
}

private struct CLIError: LocalizedError {
    let message: String
    let agentMessage: String?

    init(_ message: StaticString) {
        self.message = message.description
        agentMessage = self.message
    }

    init(detail message: String) {
        self.message = message
        agentMessage = nil
    }

    var errorDescription: String? { message }
}
