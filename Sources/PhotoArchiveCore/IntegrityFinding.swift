import Foundation

/// A file whose bytes no longer match the last trusted hash although its
/// modification date never moved.
public struct IntegrityFinding: Sendable, Equatable, Identifiable {
    public static let warningCode = "content_changed_without_edit"

    public let rootID: String
    public let rootPath: String
    public let relativePath: String
    let expectedHash: Data
    let observedHash: Data
    public let detectedAt: Date

    public var id: String { rootID + "/" + relativePath }
    public var fileURL: URL { URL(fileURLWithPath: rootPath).appendingPathComponent(relativePath) }
}
