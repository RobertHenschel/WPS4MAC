import Foundation
import WPSKit

/// The app-side conformances behind `WPAnalysisRunner`'s five seams (`54 §7`).
///
/// They live here, not in the runner, for the reason `WPSearchServiceAdapters`
/// exists: the runner must reach only the kit so the test bundle can compile it,
/// while these hold `WorkspaceController`, `WPSearchService`, `WPTagService` and
/// the LLM stack. This file is deliberately **not** in the `WPSTests` sources.

/// Reads the analysis payload from the record, through the same abstract-object
/// service every other shell page writes with.
@MainActor
struct AnalysisRecordPayloads: AnalysisPayloadReading {
    let abstractObjects: WPAbstractObjectService

    func payload(forRecordID recordID: String) async throws -> WPAnalysisPayload {
        let state = try await abstractObjects.state(for: recordID)
        return (try? WPAnalysisPayload.decode(state.providerPayload)) ?? WPAnalysisPayload()
    }
}

/// Resolves the source and lists its members: a Search Folder through the Find
/// engine, a Tag through its located member shadows.
///
/// The two branches are not symmetrical and cannot be: a Search Folder's members
/// come from `WPSearchService`, while a Tag's own `children(of:)` is empty by
/// design — the runtime union supplies its shadows — so the tag branch asks
/// `WPTagService` for exactly the set a flat tag window shows (`30 §4`).
@MainActor
struct AnalysisWorkspaceSources: AnalysisSourceEnumerating {
    unowned let workspace: WorkspaceController
    let tags: WPTagService

    func source(for payload: WPAnalysisPayload) async -> WPObject? {
        // The handle first, so a renamed or moved source still resolves; the URI
        // is the fallback for a payload written before a handle existed.
        if let handle = payload.sourceHandle,
           let object = try? await workspace.classManager.awaken(handle),
           AnalysisSourceKind.kind(ofClassName: object.className) != nil
        {
            return object
        }
        guard let uri = payload.sourceURI,
              let object = try? await workspace.resolve(uri),
              AnalysisSourceKind.kind(ofClassName: object.className) != nil
        else { return nil }
        return object
    }

    func members(
        of source: WPObject, reportingTo containerURI: ObjectURI
    ) async throws -> [WPObject] {
        if let folder = source as? WPSavedSearch {
            guard let search = workspace.search else { return [] }
            // `reportingTo` is the analysis, not the Search Folder: the progress
            // belongs in the window the owner opened (the `WPSearchGroup`
            // precedent, `37 §16.7`).
            return await search.results(for: folder, reportingTo: containerURI).objects
        }
        if let tag = source as? WPTag {
            return try await tags.memberShadows(of: tag)
        }
        throw ProviderError.notAContainer(source.uri)
    }
}

/// Bridges a listed member to the object that can answer with text.
@MainActor
struct AnalysisWorkspaceMembers: AnalysisMemberReading {
    unowned let workspace: WorkspaceController

    /// A tag lists **shadows**; only the content question goes to the target, so
    /// the listing keeps the shadow's own open/drag/tag behaviour (`54 §7.1`).
    func judgeable(for member: WPObject) async throws -> WPObject {
        guard member is WPShadow else { return member }
        return try await workspace.resolvedShadowTarget(for: member)
    }

    func text(of object: WPObject) async throws -> String {
        guard let provider = workspace.registry.provider(for: object) else {
            throw ProviderError.unresolvable(object.uri)
        }
        return try await provider.textContent(of: object)
    }

    /// The same rows the Details listing above the report is showing (`55 §17`).
    ///
    /// Reuses the shell's own column aggregation and value resolution, so the
    /// manifest cannot drift from what the owner sees on screen — and so a
    /// provider that adds a column gets it in the report for free.
    func detailRows(
        for objects: [WPObject], in container: WPObject & WPContainer
    ) async -> [[(String, String)]] {
        await workspace.analysisDetailRows(for: objects, in: container)
    }
}

/// The shell's local-model stack behind the run's inference seam. Readiness asks
/// the same three questions `LocalLLMService.usableDefaultModel()` asks but
/// **answers instead of throwing** — the `LocalLLMDetectionInference` stance
/// (`42 §7.1`), because opening an Analysis with no model configured must
/// degrade to an unfiltered listing, not raise a dialog.
@MainActor
struct AnalysisLocalLLMInference: AnalysisInferring {
    let registry: LocalLLMRegistry
    let environment: LocalLLMEnvironment
    let service: LocalLLMService

    func isReady() async -> Bool {
        guard let model = await registry.defaultModelID() else { return false }
        return environment.isVenvReady && environment.isModelDownloaded(model)
    }

    func unavailableReason() async -> String {
        guard let model = await registry.defaultModelID() else {
            return "No default model is chosen in LLM Settings."
        }
        if !environment.isVenvReady {
            return "The LLM environment is not set up in LLM Settings."
        }
        if !environment.isModelDownloaded(model) {
            return "The default model is not downloaded in LLM Settings."
        }
        return "The local model is unavailable."
    }

    func modelID() async -> String? { await registry.defaultModelID() }

    func generate(
        prompt: String, content: String, maxOutputTokens: Int
    ) async throws -> String {
        try await service.generate(
            prompt: prompt, content: content, maxOutputTokens: maxOutputTokens
        ).text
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

/// Progress through the same `ProviderHost` bridge a provider enumeration uses,
/// so a run's phases land in the ordinary bottom-of-window activity bar with no
/// bespoke UI — the `SearchHostActivitySink` route (`37 §6`).
@MainActor
struct AnalysisHostActivity: AnalysisActivityReporting {
    let host: any ProviderHost

    func begin(for uri: ObjectURI, message: String) -> ProviderActivityToken {
        host.beginContainerActivity(for: uri, message: message)
    }

    func update(_ token: ProviderActivityToken, message: String) {
        host.updateContainerActivity(token, message: message)
    }

    func end(_ token: ProviderActivityToken) { host.endContainerActivity(token) }

    func contentsChanged(_ uri: ObjectURI) { host.containerContentsChanged(uri) }
}
