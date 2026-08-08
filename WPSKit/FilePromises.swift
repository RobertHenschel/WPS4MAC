import Foundation

/// A lazily materialized file offered by a provider-backed object to macOS
/// drag destinations. The destination URL is supplied by AppKit only after a
/// drop is accepted, so remote bytes are never prefetched merely for dragging.
public struct WPSFilePromise: Sendable {
    public let fileName: String
    public let contentType: String
    private let writer: @Sendable (URL) async throws -> Void

    public init(
        fileName: String, contentType: String,
        writer: @escaping @Sendable (URL) async throws -> Void
    ) {
        self.fileName = fileName
        self.contentType = contentType
        self.writer = writer
    }

    public var hasSafeFileName: Bool {
        !fileName.isEmpty && fileName != "." && fileName != ".."
            && !fileName.contains("/") && !fileName.contains("\\")
            && !fileName.contains("\0")
    }

    public func write(to destinationURL: URL) async throws {
        try await writer(destinationURL)
    }
}

/// Optional additive provider surface for objects that can leave WPS as files.
/// This deliberately does not add a requirement to `ObjectProvider`: existing
/// API-v4 providers remain binary/source compatible and opt in explicitly.
public protocol WPSFilePromiseProviding: Sendable {
    func filePromise(for object: WPObject) -> WPSFilePromise?
}
