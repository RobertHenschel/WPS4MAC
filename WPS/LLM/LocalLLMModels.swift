import Foundation
import WPSKit

enum LocalLLMModelSource: String, Codable, Sendable, Hashable {
    case builtin
    case added
    case discovered
}

enum LocalLLMModelReadiness: Sendable, Hashable {
    case notDownloaded
    case downloadedUntested
    case ready
    case failed(String)
}

struct LocalLLMModel: Codable, Sendable, Hashable {
    var repoID: String
    var displayName: String
    var isBuiltin: Bool
    var sortOrder: Int
}

struct LocalLLMModelDisplay: Sendable, Hashable {
    let model: LocalLLMModel
    let source: LocalLLMModelSource
    let readiness: LocalLLMModelReadiness
}

private struct LocalLLMRegistryFile: Codable, Sendable {
    var schemaVersion: Int = 1
    var configuredModels: [LocalLLMModel] = []
    var defaultModelID: String?
}

/// Shell-global model configuration. Discovery is deliberately derived from
/// the shared Hugging Face cache and never persisted merely by observing it.
actor LocalLLMRegistry {
    static let builtinModels = [
        LocalLLMModel(
            repoID: "mlx-community/gemma-4-e2b-it-qat-OptiQ-4bit",
            displayName: "Gemma 4 E2B OptiQ 4-bit", isBuiltin: true, sortOrder: 0),
        LocalLLMModel(
            repoID: "mlx-community/gemma-4-e4b-it-4bit",
            displayName: "Gemma 4 E4B 4-bit", isBuiltin: true, sortOrder: 1),
    ]

    static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WPS2/LLM", isDirectory: true)
            .appendingPathComponent("models.json")
    }

    private let fileURL: URL
    private let environment: LocalLLMEnvironment
    private var file: LocalLLMRegistryFile
    private var tested: [String: LocalLLMModelReadiness] = [:]

    init(
        fileURL: URL = LocalLLMRegistry.defaultFileURL,
        environment: LocalLLMEnvironment = LocalLLMEnvironment()
    ) {
        self.fileURL = fileURL
        self.environment = environment
        self.file = Self.load(from: fileURL)
        Self.normalize(&file)
    }

    func allModels() -> [LocalLLMModelDisplay] {
        // Keep the shipped choices available even if an interrupted first run
        // left an empty or malformed registry file behind.
        Self.normalize(&file)
        let configured = file.configuredModels
        var result = configured.map { model in
            LocalLLMModelDisplay(
                model: model,
                source: model.isBuiltin ? .builtin : .added,
                readiness: readiness(for: model.repoID))
        }
        let existing = Set(configured.map(\.repoID))
        for repoID in environment.discoveredModelIDs() where !existing.contains(repoID) {
            result.append(LocalLLMModelDisplay(
                model: LocalLLMModel(
                    repoID: repoID, displayName: repoID, isBuiltin: false,
                    sortOrder: Int.max),
                source: .discovered,
                readiness: readiness(for: repoID)))
        }
        return result.sorted {
            $0.model.sortOrder != $1.model.sortOrder
                ? $0.model.sortOrder < $1.model.sortOrder
                : $0.model.displayName.localizedCaseInsensitiveCompare($1.model.displayName)
                    == .orderedAscending
        }
    }

    func defaultModelID() -> String? {
        let ids = Set(allModels().map(\.model.repoID))
        guard let id = file.defaultModelID, ids.contains(id) else {
            return Self.builtinModels[0].repoID
        }
        return id
    }

    func setDefaultModelID(_ id: String?) throws {
        let available = Set(allModels().map(\.model.repoID))
        guard let id else {
            file.defaultModelID = Self.builtinModels[0].repoID
            try persist()
            return
        }
        guard available.contains(id) else {
            throw ProviderError.operationFailed("The selected model is not available.")
        }
        file.defaultModelID = id
        try persist()
    }

    func addModel(repoID: String, displayName: String? = nil) throws {
        let trimmed = repoID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.split(separator: "/").count == 2, !trimmed.contains(" ") else {
            throw ProviderError.operationFailed("Enter a Hugging Face repository id such as owner/model.")
        }
        guard !file.configuredModels.contains(where: { $0.repoID == trimmed }) else { return }
        file.configuredModels.append(LocalLLMModel(
            repoID: trimmed,
            displayName: displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? trimmed,
            isBuiltin: false,
            sortOrder: (file.configuredModels.map(\.sortOrder).max() ?? -1) + 1))
        try persist()
    }

    func removeModel(repoID: String) throws {
        guard let model = file.configuredModels.first(where: { $0.repoID == repoID }), !model.isBuiltin else {
            throw ProviderError.unsupportedOperation("remove built-in model")
        }
        file.configuredModels.removeAll { $0.repoID == repoID }
        if file.defaultModelID == repoID { file.defaultModelID = Self.builtinModels[0].repoID }
        try persist()
    }

    func recordTestSuccess(_ repoID: String) { tested[repoID] = .ready }
    func recordTestFailure(_ repoID: String, message: String) { tested[repoID] = .failed(message) }
    func clearTestResult(_ repoID: String) { tested[repoID] = nil }

    private func readiness(for repoID: String) -> LocalLLMModelReadiness {
        if let tested = tested[repoID] { return tested }
        return environment.isModelDownloaded(repoID) ? .downloadedUntested : .notDownloaded
    }

    private static func load(from url: URL) -> LocalLLMRegistryFile {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(LocalLLMRegistryFile.self, from: data),
              decoded.schemaVersion == 1
        else { return LocalLLMRegistryFile() }
        return decoded
    }

    private static func normalize(_ file: inout LocalLLMRegistryFile) {
        for builtin in Self.builtinModels where !file.configuredModels.contains(where: { $0.repoID == builtin.repoID }) {
            file.configuredModels.append(builtin)
        }
        if file.defaultModelID == nil { file.defaultModelID = Self.builtinModels[0].repoID }
    }

    private func persist() throws {
        Self.normalize(&file)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(file).write(to: fileURL, options: .atomic)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
