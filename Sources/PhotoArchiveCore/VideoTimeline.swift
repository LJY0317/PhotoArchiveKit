import Accelerate
import AVFoundation
import CoreGraphics
import Foundation

/// A whole video as tiny pictures at a fixed interval, so that a trimmed copy can be
/// placed on the video it came from.
struct VideoTimeline: Codable, Sendable {
    static let gridSize = 12
    static let cellCount = gridSize * gridSize
    static let sampleSize = cellCount * 3
    private static let maximumSampleCount = 2400.0

    /// Always 0.5 s times a power of two, so any two timelines share their coarser step.
    let interval: Double
    let samples: Data

    var count: Int { samples.count / Self.sampleSize }

    static func interval(forDuration duration: Double) -> Double {
        var interval = 0.5
        while duration / interval > maximumSampleCount { interval *= 2 }
        return interval
    }

    static func make(asset: AVAsset, duration: Double) async -> VideoTimeline? {
        let interval = interval(forDuration: duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        // Asking for much smaller pictures makes AVFoundation skip pixels instead of averaging.
        generator.maximumSize = CGSize(width: 384, height: 384)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let times = stride(from: 0, to: duration, by: interval).map { CMTime(seconds: $0, preferredTimescale: 600) }
        var pictures: [Double: Data] = [:]
        for await result in generator.images(for: times) {
            if Task.isCancelled { return nil }
            if case let .success(requestedTime, image, _) = result {
                pictures[requestedTime.seconds] = autoreleasepool { picture(image) }
            }
        }
        return VideoTimeline(interval: interval, pictures: times.map { pictures[$0.seconds] })
    }

    /// Nil when a picture is missing in the middle. The very first or last one can be
    /// unreadable in an otherwise sound file, so its neighbour stands in.
    private init?(interval: Double, pictures: [Data?]) {
        var pictures = pictures
        if pictures.count > 2 {
            pictures[0] = pictures[0] ?? pictures[1]
            pictures[pictures.count - 1] = pictures[pictures.count - 1] ?? pictures[pictures.count - 2]
        }
        let present = pictures.compactMap(\.self)
        guard !present.isEmpty, present.count == pictures.count else { return nil }
        self.init(interval: interval, samples: Data(present.joined()))
    }

    init(interval: Double, samples: Data) {
        self.interval = interval
        self.samples = samples
    }

    /// Averaged by hand: scaling this far down in one step skips over pixels.
    static func picture(_ image: CGImage) -> Data? {
        let block = 4, size = gridSize * block
        guard let context = SimilarityFeature.squareContext(image, size: size, quality: .medium), let bytes = context.data else { return nil }
        let pixels = UnsafeRawBufferPointer(start: bytes, count: context.bytesPerRow * size)
        var sums = [Int](repeating: 0, count: sampleSize)
        for y in 0..<size {
            for x in 0..<size {
                let offset = y * context.bytesPerRow + x * 4
                let cell = (y / block * gridSize + x / block) * 3
                for channel in 0..<3 { sums[cell + channel] += Int(pixels[offset + channel]) }
            }
        }
        return Data(sums.map { UInt8($0 / (block * block)) })
    }
}

/// A timeline prepared for comparison.
struct TimelineVectors {
    static let width = VideoTimeline.cellCount
    static let colorWidth = VideoTimeline.sampleSize

    let interval: Double
    let count: Int
    /// Colours, three values per cell, one row per sample.
    let colors: [Float]
    /// Grey rows without their average and at unit length; all zero for a nearly blank picture.
    let unit: [Float]

    init(_ timeline: VideoTimeline) {
        self.init(interval: timeline.interval, colors: timeline.samples.map(Float.init))
    }

    private init(interval: Double, colors: [Float]) {
        self.interval = interval
        self.colors = colors
        count = colors.count / Self.colorWidth
        var unit = (0..<count * Self.width).map { cell in
            colors[cell * 3] * 0.299 + colors[cell * 3 + 1] * 0.587 + colors[cell * 3 + 2] * 0.114
        }
        for row in 0..<count {
            let range = row * Self.width..<(row + 1) * Self.width
            let mean = vDSP.mean(unit[range])
            let centered = vDSP.add(-mean, unit[range])
            let square = vDSP.sumOfSquares(centered)
            let isBlank = square / Float(Self.width) < 16
            unit.replaceSubrange(range, with: isBlank
                ? [Float](repeating: 0, count: Self.width)
                : vDSP.divide(centered, square.squareRoot()))
        }
        self.unit = unit
    }

    func isBlank(_ row: Int) -> Bool { vDSP.sumOfSquares(unit[range(row)]) < 0.5 }

    func range(_ row: Int) -> Range<Int> { row * Self.width..<(row + 1) * Self.width }

    /// How each picture differs from the one a second later, at unit length. Scenery that stays
    /// put cancels out, whatever the video was trimmed to. Zero where nothing moves.
    func changes() -> (rows: [Float], strengths: [Float]) {
        let step = max(1, Int((1 / interval).rounded()))
        var rows = [Float](repeating: 0, count: unit.count), strengths = [Float](repeating: 0, count: count)
        for row in 0..<max(0, count - step) where !isBlank(row) && !isBlank(row + step) {
            let change = vDSP.subtract(unit[range(row + step)], unit[range(row)])
            let square = vDSP.sumOfSquares(change)
            guard square >= 0.0005 else { continue }
            strengths[row] = square
            rows.replaceSubrange(range(row), with: vDSP.divide(change, square.squareRoot()))
        }
        return (rows, strengths)
    }

    private func colorRange(_ row: Int) -> Range<Int> { row * Self.colorWidth..<(row + 1) * Self.colorWidth }

    func resampled(to interval: Double) -> TimelineVectors {
        let step = Int((interval / self.interval).rounded())
        guard step > 1 else { return self }
        return TimelineVectors(interval: interval, colors: stride(from: 0, to: count, by: step).flatMap { colors[colorRange($0)] })
    }

    /// The same video read a fraction of a step later.
    func shifted(by fraction: Float) -> TimelineVectors {
        guard fraction > 0, count > 1 else { return self }
        var output = colors
        for row in 0..<count - 1 {
            output.replaceSubrange(colorRange(row), with: vDSP.add(
                vDSP.multiply(1 - fraction, colors[colorRange(row)]), vDSP.multiply(fraction, colors[colorRange(row + 1)])
            ))
        }
        return TimelineVectors(interval: interval, colors: output)
    }
}

/// Where two videos show the same footage.
struct VideoAlignment {
    /// Nothing beyond about a second of the other video is missing.
    let firstCoversSecond: Bool
    let secondCoversFirst: Bool
    /// False when one was cropped, captioned or otherwise altered.
    let isSamePicture: Bool
    let sharedDuration: Double

    var swapped: VideoAlignment {
        VideoAlignment(
            firstCoversSecond: secondCoversFirst, secondCoversFirst: firstCoversSecond,
            isSamePicture: isSamePicture, sharedDuration: sharedDuration
        )
    }

    /// Loose, so that captioned and cropped versions are still found.
    static let matchingPicture: Float = 0.6
    /// Strict, because an unaltered copy can be suggested for removal.
    private static let samePicture: Float = 0.9
    private static let sameMotionCorrelation: Float = 0.9
    private static let maximumCellDifference: Float = 12
    private static let minimumMotionCorrelation: Float = 0.8
    private static let minimumMotion: Float = 0.002
    private static let minimumSharedDuration = 3.0

    /// Finds the best placement of one video on the other.
    ///
    /// Alike pictures are not enough: two takes from one tripod look the same throughout.
    /// What must agree is how the picture changes over time, once the constant part is removed.
    static func find(_ a: TimelineVectors, _ b: TimelineVectors) -> VideoAlignment? {
        let interval = max(a.interval, b.interval)
        let first = a.resampled(to: interval), second = b.resampled(to: interval)
        let shorter = min(first.count, second.count)
        let minimumCount = min(shorter, Int((minimumSharedDuration / interval).rounded(.up)))
        guard minimumCount >= 3 else { return nil }

        let lags = candidateLags(first, second, minimumCount: minimumCount)
        var best: (run: Run, score: Float)?
        for fraction in [Float(0), 0.25, 0.5, 0.75] {
            let moved = second.shifted(by: fraction)
            for lag in lags {
                guard let run = Run(first, moved, lag: lag, matching: matchingPicture),
                      run.matched >= minimumCount, run.motion >= minimumMotion,
                      run.motionCorrelation >= minimumMotionCorrelation
                else { continue }
                let score = Float(run.matched) * run.motionCorrelation
                if score > best?.score ?? 0 { best = (run, score) }
            }
        }
        guard let run = best?.run else { return nil }
        let allowance = max(2, Int((1 / interval).rounded()))
        let intact = run.mismatched <= max(1, run.matched / 20)
        func covers(_ video: TimelineVectors, _ range: Range<Int>) -> Bool {
            intact && (0..<video.count).count { !range.contains($0) && !video.isBlank($0) } <= allowance
        }
        return VideoAlignment(
            firstCoversSecond: covers(second, run.second),
            secondCoversFirst: covers(first, run.first),
            isSamePicture: run.isSamePicture,
            sharedDuration: Double(run.first.count) * interval
        )
    }

    private static func candidateLags(_ a: TimelineVectors, _ b: TimelineVectors, minimumCount: Int) -> [Int] {
        let pictures = products(a.unit, a.count, b.unit, b.count)
        let changesA = withoutConstantPart(a.unit, a.count), changesB = withoutConstantPart(b.unit, b.count)
        let changes = products(changesA, a.count, changesB, b.count)
        var scored: [(lag: Int, matches: Int, change: Float)] = []
        for lag in (minimumCount - b.count)...(a.count - minimumCount) {
            var matches = 0
            var change: Float = 0
            for row in max(0, lag)..<min(a.count, b.count + lag) {
                let index = row * b.count + row - lag
                if pictures[index] >= matchingPicture { matches += 1 }
                change += changes[index]
            }
            scored.append((lag, matches, change))
        }
        let byMatches = scored.sorted { ($0.matches, $0.change) > ($1.matches, $1.change) }.prefix(6)
        let byChange = scored.sorted { $0.change > $1.change }.prefix(6)
        // The fraction only moves forward, so the step before each lag is needed too.
        return Set((byMatches + byChange).flatMap { [$0.lag, $0.lag + 1] }).sorted()
    }

    private static func products(_ a: [Float], _ rows: Int, _ b: [Float], _ columns: Int) -> [Float] {
        let width = TimelineVectors.width
        var transposed = [Float](repeating: 0, count: b.count)
        var output = [Float](repeating: 0, count: rows * columns)
        vDSP_mtrans(b, 1, &transposed, 1, vDSP_Length(width), vDSP_Length(columns))
        vDSP_mmul(a, 1, transposed, 1, &output, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(width))
        return output
    }

    private static func withoutConstantPart(_ rows: [Float], _ count: Int) -> [Float] {
        var output = rows
        let mean = average(rows, 0..<count, width: TimelineVectors.width)
        for row in 0..<count {
            let range = row * TimelineVectors.width..<(row + 1) * TimelineVectors.width
            output.replaceSubrange(range, with: vDSP.subtract(rows[range], mean))
        }
        return output
    }

    private static func average(_ rows: [Float], _ range: some Collection<Int>, width: Int) -> [Float] {
        var sum = [Float](repeating: 0, count: width)
        for row in range { vDSP.add(sum, rows[row * width..<(row + 1) * width], result: &sum) }
        return vDSP.divide(sum, Float(max(range.count, 1)))
    }

    /// The longest stretch of matching pictures at one placement.
    private struct Run {
        let first: Range<Int>
        let second: Range<Int>
        let matched: Int
        let mismatched: Int
        let motion: Float
        let motionCorrelation: Float
        let isSamePicture: Bool

        init?(_ a: TimelineVectors, _ b: TimelineVectors, lag: Int, matching: Float) {
            let width = TimelineVectors.width
            var best: (range: Range<Int>, rows: [Int], altered: Int)?
            var start = 0, rows: [Int] = [], gap = 0, altered = 0
            func close() {
                if let last = rows.last, rows.count > best?.rows.count ?? 0 { best = (start..<last + 1, rows, altered) }
                rows = []
                altered = 0
                gap = 0
            }
            for row in max(0, lag)..<max(max(0, lag), min(a.count, b.count + lag)) {
                let other = row - lag
                let likeness = vDSP.dot(a.unit[a.range(row)], b.unit[b.range(other)])
                if likeness >= matching {
                    if rows.isEmpty { start = row }
                    rows.append(row)
                    if likeness < VideoAlignment.samePicture { altered += 1 }
                    gap = 0
                } else if !(a.isBlank(row) && b.isBlank(other)) {
                    gap += 1
                    if gap > 2 { close() }
                }
            }
            close()
            guard let best else { return nil }
            first = best.range
            second = best.range.lowerBound - lag..<best.range.upperBound - lag
            matched = best.rows.count
            mismatched = best.range.count { row in
                !best.rows.contains(row) && !(a.isBlank(row) && b.isBlank(row - lag))
            }

            let others = best.rows.map { $0 - lag }
            let meanA = VideoAlignment.average(a.unit, best.rows, width: width), meanB = VideoAlignment.average(b.unit, others, width: width)
            var product: Float = 0, squareA: Float = 0, squareB: Float = 0
            for (row, other) in zip(best.rows, others) {
                let x = vDSP.subtract(a.unit[a.range(row)], meanA), y = vDSP.subtract(b.unit[b.range(other)], meanB)
                product += vDSP.dot(x, y)
                squareA += vDSP.sumOfSquares(x)
                squareB += vDSP.sumOfSquares(y)
            }
            motion = min(squareA, squareB) / Float(matched)
            motionCorrelation = product / max((squareA * squareB).squareRoot(), .leastNormalMagnitude)

            // A caption, crop or other colour leaves some cell off, even after allowing for brightness and contrast.
            let pictureA = VideoAlignment.average(a.colors, best.rows, width: TimelineVectors.colorWidth), pictureB = VideoAlignment.average(b.colors, others, width: TimelineVectors.colorWidth)
            let centeredA = vDSP.add(-vDSP.mean(pictureA), pictureA), centeredB = vDSP.add(-vDSP.mean(pictureB), pictureB)
            let gain = vDSP.dot(centeredA, centeredB) / max(vDSP.sumOfSquares(centeredB), .leastNormalMagnitude)
            let difference = vDSP.subtract(centeredA, vDSP.multiply(gain, centeredB))
            isSamePicture = vDSP.maximumMagnitude(difference) <= VideoAlignment.maximumCellDifference
                && (0.7...1.4).contains(gain)
                && best.altered <= max(2, matched / 50)
                && motionCorrelation >= VideoAlignment.sameMotionCorrelation
        }
    }
}
