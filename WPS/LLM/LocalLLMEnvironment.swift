import Foundation

enum LocalLLMEnvironmentError: LocalizedError {
    case noBaseInterpreter
    case missingRequirements
    case commandFailed(String)
    case modelNotDownloaded

    var errorDescription: String? {
        switch self {
        case .noBaseInterpreter: return "No suitable Python 3.11+ interpreter was found."
        case .missingRequirements: return "The bundled LLM requirements file is missing."
        case .commandFailed(let detail): return "LLM setup failed: \(detail)"
        case .modelNotDownloaded: return "The selected model has no downloaded weights."
        }
    }
}

/// Owns only the dedicated Python environment. Model weights stay in the
/// shared Hugging Face cache and all inspection remains filesystem-only.
final class LocalLLMEnvironment: @unchecked Sendable {
    let venvURL: URL
    private let requirementsURL: URL?

    init(supportDirectory: URL? = nil) {
        let root = supportDirectory ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WPS2/LLM", isDirectory: true)
        venvURL = root.appendingPathComponent("venv", isDirectory: true)
        requirementsURL = Bundle.main.url(forResource: "llm-requirements", withExtension: "txt")
    }

    var venvPythonURL: URL { venvURL.appendingPathComponent("bin/python") }
    var isVenvReady: Bool { FileManager.default.isExecutableFile(atPath: venvPythonURL.path) }

    func isModelDownloaded(_ repoID: String) -> Bool {
        let cache = cacheDirectory(for: repoID)
        guard !containsIncompleteFile(in: cache) else { return false }
        let snapshots = cache.appendingPathComponent("snapshots")
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: snapshots, includingPropertiesForKeys: [.isDirectoryKey]) else { return false }
        let weightExtensions = Set(["safetensors", "bin", "gguf"])
        return children.contains { snapshot in
            guard (try? snapshot.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let files = try? FileManager.default.contentsOfDirectory(
                    at: snapshot, includingPropertiesForKeys: nil)
            else { return false }
            return files.contains {
                weightExtensions.contains($0.pathExtension.lowercased())
                    && FileManager.default.fileExists(atPath: $0.path)
            }
        }
    }

    func discoveredModelIDs() -> [String] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: hubCacheRoot(), includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        return entries.compactMap { entry in
            let name = entry.lastPathComponent
            guard name.hasPrefix("models--"),
                  (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            else { return nil }
            let repo = String(name.dropFirst("models--".count)).replacingOccurrences(of: "--", with: "/")
            return repo.split(separator: "/").count >= 2 && isModelDownloaded(repo) ? repo : nil
        }.sorted()
    }

    func setUp(selectedModel: String, progress: @Sendable @escaping (String) -> Void) async throws {
        guard let requirementsURL else { throw LocalLLMEnvironmentError.missingRequirements }
        guard let base = Self.basePython() else { throw LocalLLMEnvironmentError.noBaseInterpreter }
        progress("Creating LLM environment…")
        try? FileManager.default.removeItem(at: venvURL)
        try FileManager.default.createDirectory(at: venvURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await run(base, ["-m", "venv", venvURL.path], progress: progress)
        progress("Installing local LLM dependencies…")
        try await run(venvPythonURL, ["-m", "pip", "install", "--disable-pip-version-check", "-r", requirementsURL.path], progress: progress)
        if !isModelDownloaded(selectedModel) { try await downloadModel(selectedModel, progress: progress) }
    }

    func downloadModel(_ repoID: String, progress: @Sendable @escaping (String) -> Void) async throws {
        guard isVenvReady else { throw LocalLLMEnvironmentError.commandFailed("Set up the LLM environment first.") }
        guard !isModelDownloaded(repoID) else { progress("\(repoID) is already downloaded."); return }
        progress("Downloading \(repoID)…")
        let escaped = repoID.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        try await run(venvPythonURL, ["-c", "from huggingface_hub import snapshot_download; snapshot_download(\"\(escaped)\")"], environment: ["HF_HUB_ENABLE_HF_TRANSFER": "1"], progress: progress)
    }

    /// Removes only this repository's local Hugging Face cache. The directory
    /// is moved to Trash so an accidental deletion remains recoverable.
    func trashDownloadedModel(_ repoID: String) throws {
        let root = hubCacheRoot().standardizedFileURL
        let cache = cacheDirectory(for: repoID).standardizedFileURL
        guard cache.deletingLastPathComponent() == root,
              cache.lastPathComponent.hasPrefix("models--"),
              FileManager.default.fileExists(atPath: cache.path)
        else { throw LocalLLMEnvironmentError.modelNotDownloaded }
        var trashedURL: NSURL?
        try FileManager.default.trashItem(at: cache, resultingItemURL: &trashedURL)
    }

    private func hubCacheRoot() -> URL {
        let env = ProcessInfo.processInfo.environment
        if let value = env["HF_HUB_CACHE"], !value.isEmpty { return URL(filePath: value) }
        if let value = env["HF_HOME"], !value.isEmpty { return URL(filePath: value).appendingPathComponent("hub") }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")
    }

    private func cacheDirectory(for repoID: String) -> URL {
        hubCacheRoot().appendingPathComponent("models--" + repoID.replacingOccurrences(of: "/", with: "--"))
    }

    private func containsIncompleteFile(in directory: URL) -> Bool {
        guard let enumerator = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: nil)
        else { return false }
        for case let url as URL in enumerator where url.lastPathComponent.hasSuffix(".incomplete") {
            return true
        }
        return false
    }

    private static func basePython() -> URL? {
        ["/Library/Frameworks/Python.framework/Versions/3.13/bin/python3", "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3", "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
    }

    private func run(_ executable: URL, _ arguments: [String], environment: [String: String] = [:], progress: @Sendable @escaping (String) -> Void) async throws {
        let runningProcess = CancellableProcess()
        let result = try await withTaskCancellationHandler {
            try await Task.detached { () throws -> (Int32, String) in
                try Task.checkCancellation()
                let process = Process(); process.executableURL = executable; process.arguments = arguments
                var child = ProcessInfo.processInfo.environment; environment.forEach { child[$0.key] = $0.value }; process.environment = child
                let pipe = Pipe(); process.standardOutput = pipe; process.standardError = pipe
                guard runningProcess.install(process) else { throw CancellationError() }
                defer { runningProcess.clear(process) }
                try process.run()
                runningProcess.terminateIfCancellationRequested()
                // Drain while the child runs so verbose tools cannot fill the
                // pipe and deadlock before cancellation or normal completion.
                let output = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return (
                    process.terminationStatus,
                    String(decoding: output, as: UTF8.self))
            }.value
        } onCancel: {
            runningProcess.cancel()
        }
        try Task.checkCancellation()
        if !result.1.isEmpty { result.1.split(separator: "\n").suffix(3).forEach { progress(String($0)) } }
        guard result.0 == 0 else { throw LocalLLMEnvironmentError.commandFailed(result.1.split(separator: "\n").last.map(String.init) ?? "exit code \(result.0)") }
    }
}

private final class CancellableProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancellationRequested = false

    func install(_ process: Process) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancellationRequested else { return false }
        self.process = process
        return true
    }

    func clear(_ process: Process) {
        lock.lock()
        defer { lock.unlock() }
        if self.process === process { self.process = nil }
    }

    func cancel() {
        lock.lock()
        cancellationRequested = true
        let process = self.process
        lock.unlock()
        if process?.isRunning == true { process?.terminate() }
    }

    func terminateIfCancellationRequested() {
        lock.lock()
        let shouldTerminate = cancellationRequested
        let process = self.process
        lock.unlock()
        if shouldTerminate, process?.isRunning == true { process?.terminate() }
    }
}
