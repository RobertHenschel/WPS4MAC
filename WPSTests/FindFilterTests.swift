import XCTest
import WPSKit

/// The pure predicate half of ⌘F Find (`36-find-and-filter.md §3`/`§7`/`§8`):
/// glob-within-substring matching, the inclusive whole-day date range, and the
/// numeric/byte-size bound parsing. Which rows the window then draws is view
/// code and is verified by hand.
final class FindFilterTests: XCTestCase {

    // MARK: - Pattern semantics (§3)

    private func matches(_ typed: String, _ value: String) -> Bool {
        FindPattern(typed).matches(value)
    }

    /// The §3 table, verbatim.
    func testTheDocumentedPatternTable() {
        let subject = "Quarterly report"
        XCTAssertTrue(matches("rep", subject))         // plain substring
        XCTAssertTrue(matches("re*port", subject))     // across a gap
        XCTAssertTrue(matches("q?arterly", subject))   // one-character hole
        XCTAssertTrue(matches("*", subject))           // everything
        XCTAssertTrue(matches("", subject))            // inert
    }

    func testAPatternIsNotAnchoredAtEitherEnd() {
        XCTAssertTrue(matches("uarterl", "Quarterly report"))
        XCTAssertTrue(matches("port", "Quarterly report"))
        XCTAssertTrue(matches("Quarterly report", "Quarterly report"))
        XCTAssertFalse(matches("Quarterly report!", "Quarterly report"))
    }

    func testRunsMustAppearInOrder() {
        XCTAssertTrue(matches("re*port", "revenue report"))
        // Right letters, wrong order: the second run has to follow the first.
        XCTAssertFalse(matches("port*re", "revenue report"))
        XCTAssertTrue(matches("re*port", "reporting"))
        XCTAssertFalse(matches("z*port", "Quarterly report"))
    }

    func testQuestionMarkIsExactlyOneCharacter() {
        XCTAssertTrue(matches("r?port", "report"))
        XCTAssertFalse(matches("r??port", "report"))
        XCTAssertTrue(matches("r??port", "resport"))
        // A `?` needs a character to consume; it never matches nothing.
        XCTAssertFalse(matches("report?", "report"))
    }

    func testConsecutiveStarsCollapse() {
        XCTAssertTrue(matches("**", "anything"))
        XCTAssertTrue(matches("re**port", "Quarterly report"))
        XCTAssertTrue(FindPattern("***").matchesEverything)
        XCTAssertTrue(FindPattern("").matchesEverything)
        XCTAssertFalse(FindPattern("a").matchesEverything)
    }

    func testMatchingIgnoresCaseAndDiacritics() {
        XCTAssertTrue(matches("MULLER", "Jörg Müller"))
        XCTAssertTrue(matches("müller", "JORG MULLER"))
        XCTAssertTrue(matches("j?rg", "Jörg Müller"))
    }

    func testEmptySubjectOnlyMatchesAnInertPattern() {
        XCTAssertTrue(matches("", ""))
        XCTAssertTrue(matches("*", ""))
        XCTAssertFalse(matches("a", ""))
    }

    /// There is no escape syntax, so a literal `*` is unsearchable (§12).
    func testAStarCannotBeSearchedForLiterally() {
        XCTAssertTrue(matches("a*b", "ab"))
        XCTAssertTrue(matches("a*b", "a*b"))
        XCTAssertTrue(FindPattern("*").matchesEverything)
    }

    // MARK: - Filter dispatch over DetailsValue

    private func titleFilter(_ typed: String) -> FindFilter {
        FindFilter(
            columnID: "wps.col.title", columnTitle: "Title",
            predicate: .pattern(FindPattern(typed)))
    }

    func testAnInertFilterMatchesEverythingIncludingValuelessRows() {
        let filter = titleFilter("")
        XCTAssertTrue(filter.isInert)
        XCTAssertTrue(filter.matches(.text("anything"), displayText: "anything"))
        XCTAssertTrue(filter.matches(.none, displayText: ""))
    }

    func testAValuelessRowNeverMatchesANonInertFilter() {
        XCTAssertFalse(titleFilter("a").matches(.none, displayText: ""))
        XCTAssertFalse(
            FindFilter(
                columnID: "c", columnTitle: "C",
                predicate: .numberRange(from: 0, through: 100)
            ).matches(.none, displayText: ""))
    }

    /// A pattern matches the *displayed* text, which is what makes an
    /// address-pill column and the joined Tags column searchable (§3).
    func testAPatternMatchesTheDisplayedTextNotTheRawCase() {
        let filter = titleFilter("*@acme.com")
        XCTAssertTrue(
            filter.matches(
                .text("Ada Lovelace <ada@acme.com>"),
                displayText: "Ada Lovelace <ada@acme.com>"))
        // A byte-size cell shows "1.2 MB", so that is what a pattern sees.
        XCTAssertTrue(titleFilter("MB").matches(.byteSize(1_200_000), displayText: "1.2 MB"))
    }

    /// A provider returning the wrong `DetailsValue` case for the kind it
    /// declared filters to nothing rather than mis-comparing (§3).
    func testARangeNeverMatchesAValueOfTheWrongCase() {
        let numeric = FindFilter(
            columnID: "c", columnTitle: "C", predicate: .numberRange(from: 0, through: 100))
        XCTAssertFalse(numeric.matches(.text("50"), displayText: "50"))
        XCTAssertTrue(numeric.matches(.number(50, display: "50"), displayText: "50"))
        XCTAssertTrue(numeric.matches(.byteSize(50), displayText: "50 bytes"))

        let day = FindDateBounds.parseDay("2026/03/01")!
        let range = FindDateBounds.range(lowerDay: day, upperDay: day)!
        let dated = FindFilter(
            columnID: "c", columnTitle: "C",
            predicate: .dateRange(from: range.from, until: range.until))
        XCTAssertFalse(dated.matches(.text("2026/03/01"), displayText: "2026/03/01"))
        XCTAssertTrue(dated.matches(.date(day), displayText: ""))
    }

    func testNumericRangesAreInclusiveOnBothEnds() {
        let filter = FindFilter(
            columnID: "c", columnTitle: "C", predicate: .numberRange(from: 10, through: 20))
        XCTAssertTrue(filter.matches(.number(10, display: "10"), displayText: "10"))
        XCTAssertTrue(filter.matches(.number(20, display: "20"), displayText: "20"))
        XCTAssertFalse(filter.matches(.number(9.99, display: "9.99"), displayText: "9.99"))
        XCTAssertFalse(filter.matches(.number(20.01, display: "20.01"), displayText: "20.01"))
    }

    // MARK: - Date bounds (§7)

    func testStrictDayParsingAndRoundTrip() {
        let calendar = Calendar.current
        let day = FindDateBounds.parseDay("2026/03/09")
        XCTAssertNotNil(day)
        XCTAssertEqual(FindDateBounds.text(for: day!), "2026/03/09")
        XCTAssertEqual(calendar.startOfDay(for: day!), day!)
        // One-digit month/day are accepted and normalize on the way back out.
        XCTAssertEqual(FindDateBounds.parseDay("2026/3/9"), day)
    }

    func testMalformedAndRolledOverDatesAreRejected() {
        for text in [
            "", "2026", "2026/03", "2026-03-09", "26/03/09", "2026/13/01",
            "2026/00/09", "2026/03/00", "2026/03/32", "2026/03/09/01", "abcd/03/09",
        ] {
            XCTAssertNil(FindDateBounds.parseDay(text), "\(text) should not parse")
        }
        // February 31st must be refused, not silently become March 3rd.
        XCTAssertNil(FindDateBounds.parseDay("2026/02/31"))
        XCTAssertNotNil(FindDateBounds.parseDay("2024/02/29"))  // a real leap day
        XCTAssertNil(FindDateBounds.parseDay("2026/02/29"))
    }

    func testSurroundingWhitespaceIsTolerated() {
        XCTAssertEqual(
            FindDateBounds.parseDay("  2026/03/09 "), FindDateBounds.parseDay("2026/03/09"))
    }

    /// The boundary a naive `<=` on midnight silently drops: a range whose two
    /// bounds are the same date must select that entire day (§7).
    func testASameDayRangeSelectsThatWholeDay() {
        let calendar = Calendar.current
        let day = FindDateBounds.parseDay("2026/03/09")!
        let range = FindDateBounds.range(lowerDay: day, upperDay: day)!
        let filter = FindFilter(
            columnID: "c", columnTitle: "C",
            predicate: .dateRange(from: range.from, until: range.until))

        let lastInstant = calendar.date(byAdding: .second, value: -1, to: range.until)!
        XCTAssertTrue(filter.matches(.date(day), displayText: ""))                    // 00:00:00
        XCTAssertTrue(filter.matches(.date(lastInstant), displayText: ""))            // 23:59:59
        XCTAssertFalse(filter.matches(.date(range.until), displayText: ""))           // next 00:00
        XCTAssertFalse(
            filter.matches(
                .date(calendar.date(byAdding: .second, value: -1, to: day)!),
                displayText: ""))                                                     // 23:59:59 prior
    }

    func testAMultiDayRangeIncludesBothEndDaysWhole() {
        let calendar = Calendar.current
        let lower = FindDateBounds.parseDay("2026/01/01")!
        let upper = FindDateBounds.parseDay("2026/03/31")!
        let range = FindDateBounds.range(lowerDay: lower, upperDay: upper)!
        let filter = FindFilter(
            columnID: "c", columnTitle: "C",
            predicate: .dateRange(from: range.from, until: range.until))
        let lastInstant = calendar.date(byAdding: .second, value: -1, to: range.until)!
        XCTAssertTrue(filter.matches(.date(lower), displayText: ""))
        XCTAssertTrue(filter.matches(.date(lastInstant), displayText: ""))
        XCTAssertFalse(filter.matches(.date(FindDateBounds.parseDay("2026/04/01")!), displayText: ""))
        XCTAssertFalse(filter.matches(.date(FindDateBounds.parseDay("2025/12/31")!), displayText: ""))
    }

    func testInvertedDateBoundsRefuseToBuildARange() {
        let lower = FindDateBounds.parseDay("2026/03/31")!
        let upper = FindDateBounds.parseDay("2026/01/01")!
        XCTAssertNil(FindDateBounds.range(lowerDay: lower, upperDay: upper))
    }

    /// Bounds are given as whole days regardless of the time of day carried in.
    func testRangeConstructionNormalizesToDayBoundaries() {
        let calendar = Calendar.current
        let day = FindDateBounds.parseDay("2026/03/09")!
        let midMorning = calendar.date(byAdding: .hour, value: 10, to: day)!
        let range = FindDateBounds.range(lowerDay: midMorning, upperDay: midMorning)!
        XCTAssertEqual(range.from, day)
        XCTAssertEqual(range.until, calendar.date(byAdding: .day, value: 1, to: day)!)
    }

    // MARK: - Numeric bounds (§8)

    func testPlainNumberParsing() {
        XCTAssertEqual(FindNumberBounds.parseNumber("42"), 42)
        XCTAssertEqual(FindNumberBounds.parseNumber(" -3.5 "), -3.5)
        XCTAssertNil(FindNumberBounds.parseNumber(""))
        XCTAssertNil(FindNumberBounds.parseNumber("twelve"))
        XCTAssertNil(FindNumberBounds.parseNumber("12 MB"))
    }

    func testByteSizeParsingAcceptsBareCountsAndDecimalSuffixes() {
        XCTAssertEqual(FindNumberBounds.parseByteSize("2048"), 2048)
        XCTAssertEqual(FindNumberBounds.parseByteSize("12 MB"), 12_000_000)
        XCTAssertEqual(FindNumberBounds.parseByteSize("12MB"), 12_000_000)
        XCTAssertEqual(FindNumberBounds.parseByteSize("1.5 gb"), 1_500_000_000)
        XCTAssertEqual(FindNumberBounds.parseByteSize("3 TB"), 3e12)
        XCTAssertEqual(FindNumberBounds.parseByteSize("900 B"), 900)
        XCTAssertNil(FindNumberBounds.parseByteSize(""))
        XCTAssertNil(FindNumberBounds.parseByteSize("MB"))
        XCTAssertNil(FindNumberBounds.parseByteSize("big MB"))
    }

    /// Seed text rounds outward, so a freshly targeted range column can never
    /// open already excluding a row that is showing (§8).
    func testSeedTextRoundsOutwardAndRoundTripsThroughTheParser() {
        let low = FindNumberBounds.numberText(3.4, roundingUp: false)
        let high = FindNumberBounds.numberText(3.4, roundingUp: true)
        XCTAssertEqual(low, "3")
        XCTAssertEqual(high, "4")

        // 1,234,567 bytes displays as "1.2 MB"; the seeded bounds must bracket
        // it rather than land on it.
        let bytes = 1_234_567.0
        let lowerText = FindNumberBounds.byteSizeText(bytes, roundingUp: false)
        let upperText = FindNumberBounds.byteSizeText(bytes, roundingUp: true)
        XCTAssertEqual(lowerText, "1.2 MB")
        XCTAssertEqual(upperText, "1.3 MB")
        let lower = FindNumberBounds.parseByteSize(lowerText)!
        let upper = FindNumberBounds.parseByteSize(upperText)!
        XCTAssertLessThanOrEqual(lower, bytes)
        XCTAssertGreaterThanOrEqual(upper, bytes)

        let filter = FindFilter(
            columnID: "c", columnTitle: "C",
            predicate: .numberRange(from: lower, through: upper))
        XCTAssertTrue(filter.matches(.byteSize(1_234_567), displayText: "1.2 MB"))
    }

    func testByteSizeSeedTextFallsBackToPlainBytesBelowAKilobyte() {
        XCTAssertEqual(FindNumberBounds.byteSizeText(0, roundingUp: false), "0")
        XCTAssertEqual(FindNumberBounds.byteSizeText(999, roundingUp: true), "999")
        XCTAssertEqual(FindNumberBounds.byteSizeText(1_000, roundingUp: false), "1.0 KB")
    }
}
