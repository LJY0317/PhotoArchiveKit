import CoreGraphics
import Foundation
import ImageIO
import Synchronization

/// Optional, user-installed ffmpeg/ffprobe. Used only for containers that
/// AVFoundation cannot open; every other path stays on system frameworks.
enum ExternalVideoTool {
    private struct Probe: Decodable {
        struct Format: Decodable {
            let duration: String?
            let tags: [String: String]?
        }
        struct Stream: Decodable {
            let width: Int?
            let height: Int?
            let codec_type: String?
            let codec_name: String?
            let color_space: String?
            let color_transfer: String?
            let avg_frame_rate: String?
        }
        let format: Format?
        let streams: [Stream]?
    }

    static let ffprobe = locate("ffprobe")
    static let ffmpeg = locate("ffmpeg")

    static func creationDate(of url: URL) -> (isReadable: Bool, creationTime: String?) {
        guard let format = probe(url)?.format else { return (false, nil) }
        return (true, format.tags?.first { $0.key.lowercased() == "creation_time" }?.value)
    }

    struct Geometry {
        let duration: Double
        let width: Int
        let height: Int
        let assumesRec709: Bool
        let codec: String?
        let traits: VideoTraits
    }

    static func geometry(of url: URL) -> Geometry? {
        guard let probe = probe(url), let duration = probe.format?.duration.flatMap(Double.init),
              let stream = probe.streams?.first(where: { $0.codec_type == "video" }), let width = stream.width, let height = stream.height
        else { return nil }
        // Untagged HD video is Rec. 709 to macOS; ffmpeg would assume the SD matrix.
        let isUntagged = stream.color_space.map { $0 == "unknown" } ?? true
        let rate = (stream.avg_frame_rate ?? "").split(separator: "/").compactMap { Double($0) }
        return Geometry(
            duration: duration, width: width, height: height, assumesRec709: isUntagged && height >= 720,
            codec: stream.codec_name,
            traits: VideoTraits(
                hasAudio: probe.streams?.contains { $0.codec_type == "audio" } ?? false,
                isHDR: ["smpte2084", "arib-std-b67"].contains(stream.color_transfer),
                frameRate: rate.count == 2 && rate[1] > 0 ? rate[0] / rate[1] : 0,
                hasCameraDetails: probe.format?.tags?.keys.contains { $0.lowercased().hasSuffix("make") } ?? false
            )
        )
    }

    static func frame(of url: URL, at seconds: Double, geometry: Geometry, maxPixelSize: Int) -> CGImage? {
        guard let ffmpeg else { return nil }
        let scale = "scale='min(\(maxPixelSize),iw)':-2" + (geometry.assumesRec709 ? ":in_color_matrix=bt709" : "")
        guard let data = run(ffmpeg, [
            "-nostdin", "-v", "error", "-ss", String(format: "%.3f", seconds), "-i", argument(for: url),
            "-frames:v", "1", "-vf", scale, "-f", "image2pipe", "-c:v", "png", "-"
        ]), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        // ffmpeg writes video colours without a tag. AVFoundation frames carry Rec. 709, and
        // without the same tag one video would look different through each reader.
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
        return CGColorSpace(name: CGColorSpace.coreMedia709).flatMap { image?.copy(colorSpace: $0) } ?? image
    }

    static func timeline(of url: URL, geometry: Geometry) -> VideoTimeline? {
        guard let ffmpeg, let space = CGColorSpace(name: CGColorSpace.coreMedia709) else { return nil }
        let interval = VideoTimeline.interval(forDuration: geometry.duration), size = 48, pictureSize = size * size * 3
        let scale = "scale=\(size):\(size):flags=area" + (geometry.assumesRec709 ? ":in_color_matrix=bt709" : "")
        guard let pictures = run(ffmpeg, [
            "-nostdin", "-v", "error", "-i", argument(for: url), "-map", "0:v:0",
            "-vf", "fps=\(1 / interval):round=up,\(scale),format=rgb24", "-f", "rawvideo", "-"
        ]), pictures.count.isMultiple(of: pictureSize) else { return nil }
        var samples = Data()
        for start in stride(from: 0, to: pictures.count, by: pictureSize) {
            guard let provider = CGDataProvider(data: pictures[start..<start + pictureSize] as CFData),
                  let image = CGImage(
                    width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: size * 3,
                    space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
                  ),
                  let picture = VideoTimeline.picture(image)
            else { return nil }
            samples.append(picture)
        }
        return VideoTimeline(interval: interval, samples: samples)
    }

    private static func probe(_ url: URL) -> Probe? {
        guard let ffprobe, let data = run(ffprobe, [
            "-v", "error", "-show_entries", "format=duration:format_tags:stream=codec_type,codec_name,width,height,color_space,color_transfer,avg_frame_rate",
            "-of", "json", argument(for: url)
        ]) else { return nil }
        return try? JSONDecoder().decode(Probe.self, from: data)
    }

    /// The explicit protocol keeps a file name from being read as an option or URL.
    private static func argument(for url: URL) -> String { "file:" + url.path }

    /// Apps launched from Finder do not inherit the shell's PATH.
    private static func locate(_ name: String) -> URL? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return (path.split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"])
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func run(_ executable: URL, _ arguments: [String]) -> Data? {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 && !data.isEmpty ? data : nil
    }
}

/// What a person sees of a video that macOS itself cannot open. Nothing without ffmpeg.
public struct ExternalVideoPreview: Sendable {
    public let width: Int
    public let height: Int
    public let duration: Double
    public let codec: String?
    public let traits: VideoTraits

    /// One tool at a time, so scrolling through many such videos stays cheap.
    private static let queue = DispatchQueue(label: "photoarchive.external-video-preview", qos: .userInitiated)

    public static func read(_ url: URL) async -> ExternalVideoPreview? {
        await onQueue {
            ExternalVideoTool.geometry(of: url).map {
                ExternalVideoPreview(width: $0.width, height: $0.height, duration: $0.duration, codec: $0.codec, traits: $0.traits)
            }
        }
    }

    public static func image(of url: URL, maxPixelSize: Int) async -> CGImage? {
        await onQueue {
            guard let geometry = ExternalVideoTool.geometry(of: url) else { return nil }
            // Videos often begin with a black picture.
            return ExternalVideoTool.frame(
                of: url, at: min(geometry.duration / 10, 3), geometry: geometry, maxPixelSize: maxPixelSize
            )
        }
    }

    private static func onQueue<Value: Sendable>(_ work: @escaping @Sendable () -> Value?) async -> Value? {
        let isCancelled = CancellationFlag()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: isCancelled.value ? nil : work()) }
            }
        } onCancel: {
            isCancelled.set()
        }
    }
}

private final class CancellationFlag: Sendable {
    private let state = Mutex(false)
    var value: Bool { state.withLock { $0 } }
    func set() { state.withLock { $0 = true } }
}
