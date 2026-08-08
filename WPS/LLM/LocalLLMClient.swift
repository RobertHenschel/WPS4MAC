import Foundation
import WPSKit

struct LocalLLMMeasurement: Sendable, Hashable {
    let inputTokens: Int
    let contextWindow: Int
}

protocol LocalLLMGenerating: Sendable {
    func measure(model: String, prompt: String, content: String) async throws -> LocalLLMMeasurement
    func generate(model: String, prompt: String, content: String, maxTokens: Int) async throws -> String
    func terminate() async
    func isResident(model: String) async -> Bool
}

/// JSON-lines client for the demand-started local helper. It never launches the
/// helper during construction; only measure/generate do that.
actor LocalLLMClient: LocalLLMGenerating {
    private let environment: LocalLLMEnvironment
    private let helperURL: URL
    private var process: Process?
    private var input: Pipe?
    private var output: Pipe?
    private var buffer = Data()
    private var nextID = 1
    private var residentModel: String?

    init(environment: LocalLLMEnvironment, helperURL: URL? = nil) {
        self.environment = environment
        self.helperURL = helperURL
            ?? Bundle.main.url(forResource: "local_llm_helper", withExtension: "py")
            ?? URL(filePath: "WPS/LLM/Resources/local_llm_helper.py")
    }

    func measure(model: String, prompt: String, content: String) async throws -> LocalLLMMeasurement {
        let response = try request([
            "command": "measure", "model": model, "prompt": prompt, "content": content,
        ])
        guard let count = response["token_count"] as? Int,
              let context = response["context_window"] as? Int, context > 0
        else { throw ProviderError.operationFailed("The LLM helper returned an invalid token measurement.") }
        residentModel = model
        return LocalLLMMeasurement(inputTokens: count, contextWindow: context)
    }

    func generate(model: String, prompt: String, content: String, maxTokens: Int) async throws -> String {
        let response = try request([
            "command": "generate", "model": model, "prompt": prompt,
            "content": content, "max_tokens": maxTokens,
        ])
        guard let text = response["text"] as? String else {
            throw ProviderError.operationFailed("The LLM helper returned no summary text.")
        }
        residentModel = model
        return text
    }

    func terminate() async { shutdown() }
    func isResident(model: String) async -> Bool { process?.isRunning == true && residentModel == model }

    private func request(_ fields: [String: Any]) throws -> [String: Any] {
        do { return try send(fields) }
        catch is LocalLLMTransportFailure {
            shutdown()
            do { return try send(fields) }
            catch let error as LocalLLMTransportFailure {
                throw ProviderError.operationFailed(error.message)
            }
        }
    }

    private func send(_ fields: [String: Any]) throws -> [String: Any] {
        try ensureRunning()
        guard let input, let output else { throw LocalLLMTransportFailure(message: "The LLM helper is not running.") }
        var request = fields; request["id"] = nextID; let id = nextID; nextID += 1
        var encoded = try JSONSerialization.data(withJSONObject: request); encoded.append(0x0A)
        do { try input.fileHandleForWriting.write(contentsOf: encoded) }
        catch { throw LocalLLMTransportFailure(message: "Could not send work to the LLM helper.") }
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.prefix(upTo: newline); buffer.removeSubrange(...newline)
                guard !line.isEmpty else { continue }
                guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw LocalLLMTransportFailure(message: "The LLM helper returned invalid JSON.")
                }
                if let returnedID = json["id"] as? Int, returnedID != id { continue }
                if json["ok"] as? Bool == false {
                    throw ProviderError.operationFailed(json["message"] as? String ?? "The LLM helper failed.")
                }
                return json
            }
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { throw LocalLLMTransportFailure(message: "The LLM helper exited unexpectedly.") }
            buffer.append(data)
        }
    }

    private func ensureRunning() throws {
        if process?.isRunning == true { return }
        guard environment.isVenvReady else {
            throw ProviderError.operationFailed("Set up the LLM environment in LLM Settings before summarizing.")
        }
        let process = Process(); process.executableURL = environment.venvPythonURL; process.arguments = [helperURL.path]
        var childEnvironment = ProcessInfo.processInfo.environment; childEnvironment["HF_HUB_OFFLINE"] = "1"; process.environment = childEnvironment
        let input = Pipe(); let output = Pipe(); process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw ProviderError.operationFailed("Could not launch the local LLM helper: \(error.localizedDescription)") }
        self.process = process; self.input = input; self.output = output; buffer.removeAll(); residentModel = nil
    }

    private func shutdown() {
        if let process, process.isRunning {
            let quit = ["id": nextID, "command": "quit"] as [String: Any]
            if let data = try? JSONSerialization.data(withJSONObject: quit) { try? input?.fileHandleForWriting.write(contentsOf: data + Data([0x0A])) }
            process.terminate()
        }
        process = nil; input = nil; output = nil; buffer.removeAll(); residentModel = nil
    }
}

private struct LocalLLMTransportFailure: Error { let message: String }
