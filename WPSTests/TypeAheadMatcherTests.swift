import XCTest

/// The pure half of type-ahead selection: prefix accumulation, the timeout
/// that starts a fresh prefix, and folded matching. Which row gets selected
/// and scrolled into view is the views' job and is verified by hand.
final class TypeAheadMatcherTests: XCTestCase {
    private let titles = ["Alpha", "Älbum", "Beta", "Bertha", "beta sink"]

    func testAccumulatesAPrefixWithinTheTimeout() {
        var matcher = TypeAheadMatcher()
        XCTAssertEqual(matcher.match(input: "b", at: 100, titles: titles), 2)  // Beta
        XCTAssertEqual(matcher.match(input: "e", at: 100.2, titles: titles), 2)
        XCTAssertEqual(matcher.match(input: "r", at: 100.4, titles: titles), 3)  // Bertha
    }

    func testAKeystrokeAfterTheTimeoutStartsANewPrefix() {
        var matcher = TypeAheadMatcher()
        XCTAssertEqual(matcher.match(input: "b", at: 100, titles: titles), 2)
        XCTAssertEqual(matcher.match(input: "e", at: 100.2, titles: titles), 2)
        // "a" continuing "be" would match nothing; after the timeout it is a
        // fresh prefix and must find Alpha.
        XCTAssertEqual(matcher.match(input: "a", at: 200, titles: titles), 0)
    }

    func testMatchingIgnoresCaseAndDiacritics() {
        var matcher = TypeAheadMatcher()
        XCTAssertEqual(matcher.match(input: "ALP", at: 10, titles: titles), 0)  // Alpha
        matcher.reset()
        // Both the typed text and the title fold, so a plain "alb" reaches
        // "Älbum" and a typed "älb" reaches it too.
        XCTAssertEqual(matcher.match(input: "alb", at: 20, titles: titles), 1)
        matcher.reset()
        XCTAssertEqual(matcher.match(input: "älb", at: 30, titles: titles), 1)
    }

    func testNoMatchLeavesThePrefixInPlaceSoTypingCanContinue() {
        var matcher = TypeAheadMatcher()
        XCTAssertNil(matcher.match(input: "z", at: 10, titles: titles))
        XCTAssertTrue(matcher.isActive)
        XCTAssertNil(matcher.match(input: "a", at: 10.2, titles: titles))
    }

    func testResetIfActiveOnlyReportsHandledWhenAPrefixWasPending() {
        var matcher = TypeAheadMatcher()
        XCTAssertFalse(matcher.resetIfActive())
        _ = matcher.match(input: "b", at: 10, titles: titles)
        XCTAssertTrue(matcher.resetIfActive())
        XCTAssertFalse(matcher.isActive)
        // A cleared buffer means the next keystroke matches from scratch.
        XCTAssertEqual(matcher.match(input: "a", at: 10.2, titles: titles), 0)
    }

    func testEmptyTitleListNeverMatches() {
        var matcher = TypeAheadMatcher()
        XCTAssertNil(matcher.match(input: "a", at: 10, titles: []))
    }
}
