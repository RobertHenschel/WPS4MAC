import XCTest
@testable import WPSKit

final class ShellLLMTests: XCTestCase {
    func testRegistryAlwaysIncludesBuiltInModels() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = LocalLLMRegistry(
            fileURL: directory.appendingPathComponent("models.json"),
            environment: LocalLLMEnvironment(supportDirectory: directory))

        let models = await registry.allModels()

        // Discovery reads the shared Hugging Face hub cache
        // (`HF_HUB_CACHE`/`HF_HOME`, else `~/.cache/huggingface/hub`), which the
        // temporary support directory does not redirect. Any model the developer
        // has pulled therefore shows up here legitimately, as `.discovered`, so
        // pin what this test is named for — the shipped choices are always
        // present and always the *builtin* ones — instead of asserting the whole
        // list and failing on real machine state.
        XCTAssertEqual(
            models.filter { $0.source == .builtin }.map(\.model.repoID),
            LocalLLMRegistry.builtinModels.map(\.repoID))
        XCTAssertTrue(models.allSatisfy { $0.source == .builtin || $0.source == .discovered })
    }

    @MainActor
    func testComparisonDocumentKeepsSourceVerbatimAfterDivider() {
        let object = WPObject(
            uri: ObjectURI("test://object/42"), className: "Test", providerID: "test",
            title: "Source", capabilities: [.textContent])
        let source = "first line\n\n  second line\n"
        let output = LLMOutputLauncher.comparisonDocument(
            summary: "Short summary", modelID: "owner/model", object: object, source: source,
            now: Date(timeIntervalSince1970: 0))

        XCTAssertTrue(output.contains("SUMMARY OF Source"))
        XCTAssertTrue(output.contains("Model: owner/model"))
        XCTAssertEqual(output.components(separatedBy: "CONTENT AS TEXT (VERBATIM)\n").last, source)
    }
}
