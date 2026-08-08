import Foundation

/// Bridges the engine to the shell's LLM stack (`42 §7.1`).
///
/// Readiness asks the same three questions the private
/// `LocalLLMService.usableDefaultModel()` asks — a default model is chosen, the
/// venv exists, the weights are downloaded — but **answers instead of throwing**,
/// and touches nothing that could launch Python. Automatic detection runs on a
/// selection change, and a selection change is not a command: it may leave the
/// panel saying "LLM not configured", never raise a dialog.
struct LocalLLMDetectionInference: DetectionInferring {
    let registry: LocalLLMRegistry
    let environment: LocalLLMEnvironment
    let service: LocalLLMService

    func isReady() async -> Bool {
        guard let model = await registry.defaultModelID() else { return false }
        return environment.isVenvReady && environment.isModelDownloaded(model)
    }

    func generate(prompt: String, content: String, maxOutputTokens: Int) async throws -> String {
        try await service.generate(
            prompt: prompt, content: content, maxOutputTokens: maxOutputTokens
        ).text
    }
}
