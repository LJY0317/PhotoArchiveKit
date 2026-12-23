import Foundation

/// Pairs Google Takeout JSON files with the media they describe.
///
/// Takeout does not name both sides consistently: the sidecar suffix is
/// `.json` or a (possibly cut) `.supplemental-metadata.json`, a duplicate's counter
/// sits on the media stem but after the sidecar's media name, long names are cut at
/// different lengths, and edited copies and Live Photo videos have no file of their own.
/// An ambiguous match is left unpaired instead of guessed.
struct TakeoutSidecarIndex: Sendable {
    private struct Sidecar: Decodable {
        struct TakenTime: Decodable { let timestamp: String? }
        let title: String?
        let photoTakenTime: TakenTime?
    }

    private struct Candidate {
        let path: String
        /// Media file name the sidecar refers to, possibly cut short.
        let mediaName: String
        let counter: String
        let title: String
        let takenAt: Date?
        let isTruncated: Bool

        /// A sidecar renamed or rewritten by hand can name one file and describe another that
        /// is also present. Its content is then the better witness.
        func resolvingConflict(with mediaNames: Set<String>) -> Candidate {
            guard !title.hasPrefix(mediaName), mediaNames.contains(title) else { return self }
            return Candidate(
                path: path, mediaName: title, counter: "", title: title, takenAt: takenAt, isTruncated: false
            )
        }
    }

    let mediaPathBySidecarPath: [String: String]
    let captureTimesByMediaPath: [String: Date]

    static func build(from pendingFiles: [PendingFile]) -> TakeoutSidecarIndex {
        var sidecarsByDirectory: [String: [Candidate]] = [:]
        var mediaByDirectory: [String: [PendingFile]] = [:]
        for pending in pendingFiles where pending.root.provenance == .googleTakeout {
            let directory = normalizedPath(pending.url.deletingLastPathComponent())
            if pending.type.mediaKind != .sidecar {
                mediaByDirectory[directory, default: []].append(pending)
            } else if let candidate = candidate(for: pending.url) {
                sidecarsByDirectory[directory, default: []].append(candidate)
            }
        }

        var mediaPathBySidecarPath: [String: String] = [:]
        var captureTimes: [String: Date] = [:]
        for (directory, sidecars) in sidecarsByDirectory {
            let media = mediaByDirectory[directory] ?? []
            let mediaNames = Set(media.map { normalizedName($0.url.lastPathComponent) })
            let sidecars = sidecars.map { $0.resolvingConflict(with: mediaNames) }
            let exact = Dictionary(grouping: sidecars) { key($0.mediaName, $0.counter) }
            let truncated = sidecars.filter(\.isTruncated)
            var sidecarByName: [String: Candidate] = [:]

            for file in media {
                let name = normalizedName(file.url.lastPathComponent)
                guard let match = directMatch(name: name, exact: exact, truncated: truncated) else { continue }
                sidecarByName[name] = match
                mediaPathBySidecarPath[match.path] = normalizedPath(file.url)
            }
            // Edited copies and Live Photo videos describe the same shot as their original.
            for file in media {
                let name = normalizedName(file.url.lastPathComponent)
                let match = sidecarByName[name] ?? relatedOriginal(
                    of: name,
                    kind: file.type.mediaKind,
                    media: media
                ).flatMap { sidecarByName[$0] ?? directMatch(name: $0, exact: exact, truncated: truncated) }
                if let takenAt = match?.takenAt {
                    captureTimes[normalizedPath(file.url)] = takenAt
                }
            }
        }
        return TakeoutSidecarIndex(
            mediaPathBySidecarPath: mediaPathBySidecarPath,
            captureTimesByMediaPath: captureTimes
        )
    }

    func hasCaptureTime(for url: URL) -> Bool {
        captureTimesByMediaPath[Self.normalizedPath(url)] != nil
    }

    static func normalizedPath(_ url: URL) -> String {
        url.standardizedFileURL.path.decomposedStringWithCanonicalMapping
    }

    // MARK: - Names

    /// Takeout cuts the name in front of `.json` at 46 bytes.
    private static let sidecarNameLimit = 46
    private static let supplementalSuffix = ".supplemental-metadata"

    /// Google localizes the suffix of an edited copy.
    private static let editedSuffixes = [
        "-edited", "-수정됨", "-編集済み", "-bearbeitet", "-modifié", "-modificato",
        "-editado", "-bewerkt", "-edytowane", "-已修改", "-已編輯"
    ].map { $0.decomposedStringWithCanonicalMapping.lowercased() }

    private static func candidate(for url: URL) -> Candidate? {
        guard url.pathExtension.lowercased() == "json",
              let data = try? Data(contentsOf: url),
              let sidecar = try? JSONDecoder().decode(Sidecar.self, from: data),
              let title = sidecar.title, !title.isEmpty,
              sidecar.photoTakenTime != nil || SupportedFileTypes.classify(url: URL(fileURLWithPath: "/" + title)) != nil
        else { return nil }

        let base = normalizedName(url.deletingPathExtension().lastPathComponent)
        let (uncounted, counter) = splitCounter(base)
        let mediaName = removingSupplementalSuffix(uncounted)
        return Candidate(
            path: normalizedPath(url),
            mediaName: mediaName,
            counter: counter,
            title: normalizedName(title),
            takenAt: sidecar.photoTakenTime?.timestamp
                .flatMap(TimeInterval.init)
                .map(Date.init(timeIntervalSince1970:)),
            isTruncated: uncounted.precomposedStringWithCanonicalMapping.utf8.count >= sidecarNameLimit - 1
        )
    }

    private static func directMatch(
        name: String,
        exact: [String: [Candidate]],
        truncated: [Candidate]
    ) -> Candidate? {
        // "photo (1).jpg" can be the real title, so the literal name wins over the counter form.
        if let literal = unique(exact[key(name, "")]) { return literal }
        let file = name as NSString
        let (stem, counter) = splitCounter(file.deletingPathExtension)
        let original = file.pathExtension.isEmpty ? stem : stem + "." + file.pathExtension
        if !counter.isEmpty, let counted = unique(exact[key(original, counter)]) { return counted }
        return unique(truncated.filter {
            $0.counter == counter
                && original.hasPrefix($0.mediaName)
                && $0.title.hasPrefix(stem)
                && ($0.title as NSString).pathExtension == file.pathExtension
        })
    }

    private static func relatedOriginal(
        of name: String,
        kind: MediaKind,
        media: [PendingFile]
    ) -> String? {
        let file = name as NSString
        let (stem, counter) = splitCounter(file.deletingPathExtension)
        if let suffix = editedSuffixes.first(where: { stem.hasSuffix($0) }) {
            return String(stem.dropLast(suffix.count)) + counter + "." + file.pathExtension
        }
        guard kind == .video else { return nil }
        let stills = media.filter {
            $0.type.mediaKind == .image
                && normalizedName($0.url.deletingPathExtension().lastPathComponent) == file.deletingPathExtension
        }
        return stills.count == 1 ? normalizedName(stills[0].url.lastPathComponent) : nil
    }

    private static func splitCounter(_ stem: String) -> (stem: String, counter: String) {
        guard let range = stem.range(of: #"\([0-9]+\)$"#, options: .regularExpression),
              range.lowerBound > stem.startIndex
        else { return (stem, "") }
        return (String(stem[..<range.lowerBound]), String(stem[range]))
    }

    private static func removingSupplementalSuffix(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."),
              dot > name.startIndex,
              supplementalSuffix.hasPrefix(name[dot...])
        else { return name }
        return String(name[..<dot])
    }

    private static func normalizedName(_ name: String) -> String {
        name.decomposedStringWithCanonicalMapping.lowercased()
    }

    private static func key(_ name: String, _ counter: String) -> String { name + "\u{0}" + counter }

    private static func unique(_ candidates: [Candidate]?) -> Candidate? {
        candidates?.count == 1 ? candidates?.first : nil
    }
}

enum TakeoutSidecarImporter {
    static func applyCaptureTimes(
        to resources: inout [ProbedResource],
        index sidecarIndex: TakeoutSidecarIndex
    ) {
        for index in resources.indices where resources[index].mediaKind != .sidecar {
            guard let instant = sidecarIndex.captureTimesByMediaPath[
                TakeoutSidecarIndex.normalizedPath(resources[index].url)
            ] else { continue }
            let existing = resources[index].captureTime
            if existing?.confidence == .trusted, existing?.instant != nil { continue }
            resources[index].captureTime = CaptureTime(
                localTimestamp: existing?.localTimestamp,
                utcOffset: existing?.utcOffset,
                instant: instant,
                source: .googleTakeoutPhotoTakenTime,
                confidence: .providerSidecar
            )
        }
    }
}
