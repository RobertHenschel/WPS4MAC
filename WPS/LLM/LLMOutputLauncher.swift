import AppKit
import Foundation
import WPSKit

@MainActor
protocol LLMOutputLaunching {
    func writeAndOpen(summary: String, modelID: String, object: WPObject, source: String) throws -> URL
}

@MainActor
final class LLMOutputLauncher: LLMOutputLaunching {
    static let divider = String(repeating: "=", count: 80)
    private let fileManager: FileManager
    private let opener: (URL) -> Bool

    init(
        fileManager: FileManager = .default,
        opener: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }
    ) {
        self.fileManager = fileManager; self.opener = opener
    }

    func writeAndOpen(summary: String, modelID: String, object: WPObject, source: String) throws -> URL {
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("WPS2-Summaries-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = "Summary of \(safeFilename(object.title)).txt"
        let fileURL = directory.appendingPathComponent(filename)
        let output = Self.comparisonDocument(
            summary: summary, modelID: modelID, object: object, source: source)
        guard let data = output.data(using: .utf8) else {
            throw ProviderError.operationFailed("Could not encode the summary as UTF-8 text.")
        }
        try data.write(to: fileURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        guard opener(fileURL) else {
            try? fileManager.removeItem(at: fileURL)
            throw ProviderError.operationFailed("No application is registered to open .txt files.")
        }
        return fileURL
    }

    static func comparisonDocument(summary: String, modelID: String, object: WPObject, source: String, now: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        let prefix = """
        SUMMARY OF \(object.title)

        \(summary)

        Source: \(object.uri.rawValue)
        Model: \(modelID)
        Generated: \(formatter.string(from: now))

        \(divider)
        CONTENT AS TEXT (VERBATIM)

        """
        // Source is intentionally appended without trimming or normalization.
        return prefix + source
    }

    private func safeFilename(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Object" : String(cleaned.prefix(120))
    }
}
