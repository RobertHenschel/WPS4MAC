import Foundation
import WPSKit

/// The Analysis runner's **frontier** seam (`56 §7.3`) — `AnalysisLocalLLMInference`'s
/// twin, over the CLI-agent stack instead of the local MLX one.
///
/// It lives beside the runner rather than in `WPAnalysisAdapters.swift` for one
/// reason: it holds no `WorkspaceController`, only the frontier registry and
/// service, so the test bundle compiles it and the whole routing contract is
/// covered directly.
///
/// **Readiness answers rather than throws**, the `42 §7.1` stance every
/// inference seam in this shell takes, so a stage routed to Frontier with
/// nothing designated degrades to the stage's own unavailable path instead of
/// raising a dialog. It **never falls back to the local model** (D2): the owner
/// asked for the stronger model, and quietly answering with a weaker one is the
/// dishonesty plan 55 already forbids.
@MainActor
struct AnalysisFrontierInference: AnalysisInferring {
    let registry: FrontierLLMRegistry
    let service: FrontierLLMService

    func isReady() async -> Bool { await service.isReady() }

    func unavailableReason() async -> String {
        await service.unavailableReason() ?? "The Frontier model is unavailable."
    }

    func modelID() async -> String? { await service.modelID() }

    func generate(
        prompt: String, content: String, maxOutputTokens: Int
    ) async throws -> String {
        try await service.generate(
            prompt: prompt, content: content, maxOutputTokens: maxOutputTokens)
    }

    func partition(
        prompt: String, content: String, outputBudget: Int
    ) async throws -> [String] {
        try await service.partition(
            prompt: prompt, content: content, outputBudget: outputBudget)
    }

    func measure(prompt: String, content: String) async throws -> AnalysisMeasurement {
        let measurement = try await service.measure(prompt: prompt, content: content)
        return AnalysisMeasurement(
            inputTokens: measurement.inputTokens,
            contextWindow: measurement.contextWindow)
    }
}
