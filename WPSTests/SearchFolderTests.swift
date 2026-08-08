import XCTest
import WPSKit

/// Search Folders (`37-search-folders.md`): the payload codec, the group URI
/// grammar, the dispatch planning rules, the shared criterion semantics, and both
/// adopters' pure halves (the IMAP `UID SEARCH` compiler + exact evaluator, and
/// Notion's schema-field mapping + evaluator).
///
/// The engine's own network dispatch, the notebook pages, and the grouped windows
/// are owner-verified (`37 §13`).
final class SearchFolderTests: XCTestCase {

    // MARK: - Payload (§3.2)

    func testPayloadRoundTripsThroughBinaryPlist() throws {
        let query = ObjectSearchQuery(
            sources: [SearchSource(
                providerID: "org.wps.imap", scopeIDs: ["imap://a"],
                includeRoots: ["imap://a/mailbox/INBOX"], excludeRoots: ["imap://a/mailbox/Junk"])],
            groups: [SearchCriteriaGroup(
                providerID: "org.wps.imap", typeID: "org.wps.imap.message",
                conjunction: .all,
                criteria: [SearchCriterion(
                    fieldID: "imap.subject", op: .matches, value: "re*port")])])
        let payload = WPSavedSearchPayload(query: query, groupByType: true)
        let decoded = try WPSavedSearchPayload.decode(payload.encoded())
        XCTAssertEqual(decoded, payload)
        XCTAssertEqual(decoded.query.sources.first?.includeRoots, ["imap://a/mailbox/INBOX"])
        XCTAssertEqual(decoded.query.groups.first?.criteria.first?.value, "re*port")
    }

    /// The ADR-0089 rule: this payload is reached through a lenient decode, so a
    /// record written before a field existed must still decode.
    func testPayloadDecodesWhenLaterKeysAreAbsent() throws {
        let minimal: [String: Any] = ["schemaVersion": 1]
        let data = try PropertyListSerialization.data(
            fromPropertyList: minimal, format: .binary, options: 0)
        let decoded = try WPSavedSearchPayload.decode(data)
        XCTAssertTrue(decoded.query.sources.isEmpty)
        XCTAssertTrue(decoded.query.groups.isEmpty)
        // Flat is the default for a search, unlike a tag (`37 §3.2`).
        XCTAssertFalse(decoded.groupByType)
    }

    func testPayloadRejectsAFutureSchemaVersion() throws {
        let future: [String: Any] = ["schemaVersion": 99]
        let data = try PropertyListSerialization.data(
            fromPropertyList: future, format: .binary, options: 0)
        XCTAssertThrowsError(try WPSavedSearchPayload.decode(data))
    }

    func testAFreshPayloadHasNoSearchableWork() {
        // A virgin Search Folder must open instantly and empty (`37 §3.2`).
        XCTAssertFalse(WPSearchPlanning.hasSearchableWork(WPSavedSearchPayload().query))
    }

    // MARK: - Group URI grammar (§3.3)

    func testGroupURIRoundTrips() {
        let uri = WPSearchGroupURI.uri(
            searchRecordID: "rec-1", memberClassName: "org.wps.imap.message")
        let parsed = WPSearchGroupURI.parse(uri)
        XCTAssertEqual(parsed?.searchRecordID, "rec-1")
        XCTAssertEqual(parsed?.memberClassName, "org.wps.imap.message")
    }

    /// The `isSafeRecordID` lesson (ADR-0097): a decoded record ID may contain a
    /// slash, so both segments are percent-encoded.
    func testGroupURISurvivesSlashesInEitherSegment() {
        let uri = WPSearchGroupURI.uri(
            searchRecordID: "a/b", memberClassName: "some/class")
        XCTAssertFalse(uri.rawValue.dropFirst("wpssearch://group/".count).contains("a/b"))
        let parsed = WPSearchGroupURI.parse(uri)
        XCTAssertEqual(parsed?.searchRecordID, "a/b")
        XCTAssertEqual(parsed?.memberClassName, "some/class")
    }

    func testGroupURIRejectsForeignAndMalformedIdentities() {
        XCTAssertNil(WPSearchGroupURI.parse(ObjectURI("wpstag://group/x/class/y")))
        XCTAssertNil(WPSearchGroupURI.parse(ObjectURI("wpssearch://group/x")))
        XCTAssertNil(WPSearchGroupURI.parse(ObjectURI("wpssearch://group/x/class/")))
        // There is deliberately no Unresolved form: results are live objects.
        XCTAssertNil(WPSearchGroupURI.parse(ObjectURI("wpssearch://group/x/unresolved")))
    }

    // MARK: - Dispatch planning (§4.1)

    private func imapGroup(
        _ criteria: [SearchCriterion], conjunction: SearchConjunction = .all,
        typeID: String = "org.wps.imap.message"
    ) -> SearchCriteriaGroup {
        SearchCriteriaGroup(
            providerID: "imap", typeID: typeID, conjunction: conjunction, criteria: criteria)
    }

    private var subjectCriterion: SearchCriterion {
        SearchCriterion(fieldID: "imap.subject", op: .matches, value: "x")
    }

    func testPlanningEmitsOneSliceForEachClassOfEachSource() {
        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap"), SearchSource(providerID: "notion")],
            groups: [
                imapGroup([subjectCriterion]),
                imapGroup([subjectCriterion], typeID: "other"),
                SearchCriteriaGroup(
                    providerID: "notion", typeID: "notion.row", conjunction: .all,
                    criteria: [SearchCriterion(
                        fieldID: "notion.title", op: .matches, value: "y")]),
            ])
        let slices = WPSearchPlanning.slices(for: query)
        XCTAssertEqual(slices.count, 3)
        // Source order is the query's own, then first-seen class order.
        XCTAssertEqual(slices.map(\.providerID), ["imap", "imap", "notion"])
        XCTAssertEqual(slices[0].typeID, "org.wps.imap.message")
        XCTAssertEqual(slices[1].typeID, "other")
    }

    func testPlanningPassesEveryGroupOfOneClassInASingleSlice() {
        // All of a class's groups go in one call so the provider unions them
        // itself rather than paying a round-trip per group (the V1 rule).
        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap")],
            groups: [imapGroup([subjectCriterion]), imapGroup([subjectCriterion], conjunction: .any)])
        let slices = WPSearchPlanning.slices(for: query)
        XCTAssertEqual(slices.count, 1)
        XCTAssertEqual(slices[0].groups.count, 2)
    }

    func testPlanningDropsEmptyGroupsAndSourcelessGroups() {
        let query = ObjectSearchQuery(
            sources: [SearchSource(providerID: "imap")],
            groups: [
                imapGroup([]),  // empty: matches nothing, so never dispatched
                SearchCriteriaGroup(
                    providerID: "notion", typeID: "notion.row", conjunction: .all,
                    criteria: [subjectCriterion]),  // provider is not a source
            ])
        XCTAssertTrue(WPSearchPlanning.slices(for: query).isEmpty)
        XCTAssertFalse(WPSearchPlanning.hasSearchableWork(query))
    }

    func testPlanningKeepsASourceWithNoGroupsOutOfTheWork() {
        let query = ObjectSearchQuery(sources: [SearchSource(providerID: "imap")], groups: [])
        XCTAssertFalse(WPSearchPlanning.hasSearchableWork(query))
    }

    // MARK: - Operator vocabulary (§7.3)

    func testOperatorsFollowTheFindSemanticsPerValueKind() {
        XCTAssertEqual(SearchOperator.operators(for: .text), [.matches, .notMatches])
        XCTAssertEqual(SearchOperator.operators(for: .date), [.dateRange, .withinLast])
        XCTAssertEqual(SearchOperator.operators(for: .number), [.numberRange])
        XCTAssertEqual(SearchOperator.operators(for: .boolean), [.isTrue, .isFalse])
        XCTAssertTrue(SearchOperator.dateRange.isRange)
        XCTAssertTrue(SearchOperator.numberRange.isRange)
        XCTAssertFalse(SearchOperator.matches.isRange)
        XCTAssertTrue(SearchOperator.notMatches.isNegative)
        XCTAssertTrue(SearchOperator.isTrue.isValueless)
    }

    // MARK: - Shared criterion evaluation (§7.3)

    private func criterion(
        _ op: SearchOperator, _ value: String, _ second: String? = nil,
        field: String = "f"
    ) -> SearchCriterion {
        SearchCriterion(fieldID: field, op: op, value: value, secondValue: second)
    }

    func testTextCriteriaUseTheFindPatternSemantics() {
        let matches = criterion(.matches, "re*port")
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            matches, value: .text("Quarterly report")))
        // `*` spans an *empty* gap too, so the runs may be adjacent.
        XCTAssertTrue(SearchCriterionEvaluator.matches(matches, value: .text("Report")))
        // A genuine non-match: "port" with no "re" before it.
        XCTAssertFalse(SearchCriterionEvaluator.matches(matches, value: .text("Airport")))
        // Folding: the same rule ⌘F and type-ahead use.
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.matches, "QUARTERLY"), value: .text("Quärterly")))
        // An inert pattern constrains nothing.
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.matches, ""), value: .none))
    }

    func testAPositiveTextCriterionFailsOnAMissingValue() {
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.matches, "x"), value: .none))
    }

    /// The plan-32 rule: a negative comparison over a multi-valued field must be
    /// all-of, so "To does not match purdue.edu" fails when *any* recipient does.
    func testNegativeTextCriteriaAreAllOfOverAMultiValuedField() {
        let recipients = SearchFieldValue.texts(["a@iu.edu", "b@purdue.edu"])
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.notMatches, "purdue.edu"), value: recipients))
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.notMatches, "example.com"), value: recipients))
        // Positive stays any-of.
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.matches, "purdue.edu"), value: recipients))
    }

    func testDateRangeCoversWholeDaysIncludingTheSameDayCase() throws {
        let day = try XCTUnwrap(FindDateBounds.parseDay("2026/03/09"))
        let sameDay = criterion(.dateRange, "2026/03/09", "2026/03/09")
        XCTAssertTrue(SearchCriterionEvaluator.matches(sameDay, value: .date(day)))
        // 23:59 on that day is still in range — the boundary a naive `<=` on
        // midnight silently drops.
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            sameDay, value: .date(day.addingTimeInterval(86_399))))
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            sameDay, value: .date(day.addingTimeInterval(86_400))))
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            sameDay, value: .date(day.addingTimeInterval(-1))))
    }

    func testDateRangeEndsMayBeOpen(){
        let day = FindDateBounds.parseDay("2026/03/09")!
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.dateRange, "2026/01/01", ""), value: .date(day)))
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.dateRange, "", "2026/12/31"), value: .date(day)))
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.dateRange, "2026/04/01", ""), value: .date(day)))
    }

    func testWithinLastUsesHours() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.withinLast, "24"),
            value: .date(now.addingTimeInterval(-3600)), now: now))
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.withinLast, "24"),
            value: .date(now.addingTimeInterval(-90_000)), now: now))
    }

    func testNumberRangeIsInclusiveAndUnderstandsByteSizes() {
        let range = criterion(.numberRange, "10", "20")
        XCTAssertTrue(SearchCriterionEvaluator.matches(range, value: .number(10)))
        XCTAssertTrue(SearchCriterionEvaluator.matches(range, value: .number(20)))
        XCTAssertFalse(SearchCriterionEvaluator.matches(range, value: .number(21)))
        // A size field parses `1 MB` the way the Size column's ⌘F range does.
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.numberRange, "1 MB", "2 MB"), value: .number(1_500_000),
            isByteSize: true))
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.numberRange, "1 MB", "2 MB"), value: .number(500_000),
            isByteSize: true))
    }

    func testAValueOfTheWrongCaseNeverMatches() {
        // A provider returning text for a field it declared a date filters to
        // nothing rather than mis-comparing (the `FindFilter` rule).
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.dateRange, "2026/01/01", "2026/12/31"), value: .text("2026/06/01")))
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.numberRange, "1", "2"), value: .text("1")))
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            criterion(.isTrue, ""), value: .text("Yes")))
    }

    func testSatisfiedIsAlwaysMet() {
        // The server-authoritative case (IMAP Message Text): already applied, so
        // this pass must not re-judge it.
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.matches, "anything"), value: .satisfied))
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            criterion(.notMatches, "anything"), value: .satisfied))
    }

    /// Two criteria: "a matches a" (true) and "b matches b" (false, or unknown).
    private func twoCriteriaGroup(_ conjunction: SearchConjunction) -> SearchCriteriaGroup {
        SearchCriteriaGroup(
            providerID: "p", typeID: "t", conjunction: conjunction,
            criteria: [criterion(.matches, "a", field: "a"),
                       criterion(.matches, "b", field: "b")])
    }

    func testGroupConjunctions() {
        let values: [String: SearchFieldValue] = ["a": .text("a"), "b": .text("zzz")]
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            group: twoCriteriaGroup(.all), value: { values[$0.fieldID] }))
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            group: twoCriteriaGroup(.any), value: { values[$0.fieldID] }))
    }

    /// An unknown field fails Match All and is skipped in Match Any (`37 §9`) —
    /// what "that field came from another scope" must mean.
    func testAnUnknownFieldFailsMatchAllAndIsSkippedInMatchAny() {
        let onlyA: [String: SearchFieldValue] = ["a": .text("a")]
        XCTAssertFalse(SearchCriterionEvaluator.matches(
            group: twoCriteriaGroup(.all), value: { onlyA[$0.fieldID] }))
        XCTAssertTrue(SearchCriterionEvaluator.matches(
            group: twoCriteriaGroup(.any), value: { onlyA[$0.fieldID] }))
    }

    func testAnEmptyGroupMatchesNothingRatherThanEverything() {
        let empty = SearchCriteriaGroup(
            providerID: "p", typeID: "t", conjunction: .all, criteria: [])
        XCTAssertFalse(
            SearchCriterionEvaluator.matches(group: empty, value: { _ in .text("x") }))
    }

    /// The closure sees the whole criterion, not just the field id — which is
    /// what lets Notion tell a checkbox from a select option named "Yes".
    func testTheValueClosureReceivesTheCriterion() {
        var seen: [SearchOperator] = []
        _ = SearchCriterionEvaluator.matches(
            group: twoCriteriaGroup(.all),
            value: { criterion in
                seen.append(criterion.op)
                return .text(criterion.value)
            })
        XCTAssertEqual(seen, [.matches, .matches])
    }
}

/// How a stored include/exclude root is labelled in the Sources page
/// (`37 §16.6`). "INBOX" alone is ambiguous once more than one account is
/// configured, and that ambiguity is what hid the dropped-account bug of `§16.4`.
final class SearchRootLabelTests: XCTestCase {

    func testAMailboxRootIsQualifiedByItsAccount() {
        XCTAssertEqual(
            WPSearchRootLabel.text(
                scopeName: "Cendio", title: "INBOX", isWholeScope: false,
                isMissing: false, fallback: "imap://x/mailbox/INBOX"),
            "Cendio ▸ INBOX")
    }

    /// The whole-account case is spelled out: "Cendio" alone, sitting next to
    /// "Cendio ▸ INBOX", reads like a half-drawn row rather than "everything".
    func testAWholeScopeRootSaysSo() {
        XCTAssertEqual(
            WPSearchRootLabel.text(
                scopeName: "Cendio", title: nil, isWholeScope: true,
                isMissing: false, fallback: "abstract://acc"),
            "Cendio (all folders)")
    }

    func testMissingIsAppendedToWhateverCouldBeNamed() {
        XCTAssertEqual(
            WPSearchRootLabel.text(
                scopeName: "IU", title: "xInbox", isWholeScope: false,
                isMissing: true, fallback: "raw"),
            "IU ▸ xInbox (missing)")
        // A root that resolved to nothing and whose provider names no scope still
        // shows the raw URI rather than an empty row.
        XCTAssertEqual(
            WPSearchRootLabel.text(
                scopeName: nil, title: nil, isWholeScope: false,
                isMissing: true, fallback: "imap://x/mailbox/Gone"),
            "imap://x/mailbox/Gone (missing)")
    }

    /// A provider that does not implement `WPSearchRootScoping` degrades to the
    /// object's own title — the behaviour before this change.
    func testAnUnqualifiedRootFallsBackToItsTitle() {
        XCTAssertEqual(
            WPSearchRootLabel.text(
                scopeName: nil, title: "INBOX", isWholeScope: false,
                isMissing: false, fallback: "raw"),
            "INBOX")
    }
}

/// Opening a result group (`37 §16.7`). Owner report: it re-ran the *whole*
/// search — every provider, not just the group's class — and showed the progress
/// in the **parent** window rather than the one that had just opened.
final class SearchGroupDispatchTests: XCTestCase {

    private func query() -> ObjectSearchQuery {
        ObjectSearchQuery(
            sources: [
                SearchSource(providerID: "imap"), SearchSource(providerID: "notion"),
            ],
            groups: [
                SearchCriteriaGroup(
                    providerID: "imap", typeID: "org.wps.imap.message", conjunction: .all,
                    criteria: [SearchCriterion(
                        fieldID: "imap.from", op: .matches, value: "purdue")]),
                SearchCriteriaGroup(
                    providerID: "notion", typeID: "org.wps.notion.row", conjunction: .all,
                    criteria: [SearchCriterion(
                        fieldID: "notion.title", op: .matches, value: "purdue")]),
            ])
    }

    func testOpeningAGroupDispatchesOnlyThatClassesSlice() {
        let all = WPSearchPlanning.slices(for: query())
        XCTAssertEqual(all.count, 2)
        // Opening "Messages" must not go and query Notion as well.
        let messages = WPSearchPlanning.slices(
            for: query(), memberClassName: "org.wps.imap.message")
        XCTAssertEqual(messages.map(\.providerID), ["imap"])
        let rows = WPSearchPlanning.slices(
            for: query(), memberClassName: "org.wps.notion.row")
        XCTAssertEqual(rows.map(\.providerID), ["notion"])
    }

    /// Narrowing keys on the search `typeID`, which both adopters set to their
    /// class name. A provider that uses some other typeID cannot be narrowed this
    /// way, so the full set runs and the caller's class filter still applies —
    /// never a silently empty group.
    func testAnUnmatchedClassFallsBackToTheFullDispatch() {
        let slices = WPSearchPlanning.slices(
            for: query(), memberClassName: "org.wps.some.other.class")
        XCTAssertEqual(slices.count, 2)
    }

    func testNarrowingCannotResurrectAnEmptyQuery() {
        // Narrowing must not turn "no work" into work.
        XCTAssertTrue(
            WPSearchPlanning.slices(
                for: ObjectSearchQuery(), memberClassName: "org.wps.imap.message").isEmpty)
    }
}

/// Going concurrent (`37 §16.8`) risks exactly three things, all of which live in
/// `WPSearchPlanning.union`: result order, de-duplication across slices, and the
/// cap. Providers now answer in whatever order they finish.
final class SearchUnionTests: XCTestCase {

    func testResultsAreOrderedBySliceNotByCompletion() {
        // The per-slice slots are filled by index, so the union is the query's
        // source order however the tasks happened to finish.
        let union = WPSearchPlanning.union(
            [["imap-1", "imap-2"], ["notion-1"]], cap: 100, key: { $0 })
        XCTAssertEqual(union.items, ["imap-1", "imap-2", "notion-1"])
        XCTAssertFalse(union.truncated)
    }

    func testDuplicatesAreDroppedAcrossSlicesKeepingTheFirst() {
        let union = WPSearchPlanning.union(
            [["a", "b"], ["b", "c"], ["a"]], cap: 100, key: { $0 })
        XCTAssertEqual(union.items, ["a", "b", "c"])
    }

    func testTheCapTruncatesAndSaysSo() {
        let union = WPSearchPlanning.union(
            [["a", "b"], ["c", "d"]], cap: 3, key: { $0 })
        XCTAssertEqual(union.items, ["a", "b", "c"])
        XCTAssertTrue(union.truncated)
    }

    /// Exactly at the cap is not truncation — the listing really is complete.
    func testExactlyAtTheCapIsNotReportedAsTruncated() {
        let union = WPSearchPlanning.union([["a", "b"]], cap: 2, key: { $0 })
        XCTAssertEqual(union.items.count, 2)
        XCTAssertFalse(union.truncated)
    }

    func testAFailedSliceContributesNothingWithoutDisturbingTheOthers() {
        // A failed slice leaves its slot empty; the ordering of the rest holds.
        let union = WPSearchPlanning.union(
            [["imap-1"], [], ["notion-1"]], cap: 100, key: { $0 })
        XCTAssertEqual(union.items, ["imap-1", "notion-1"])
    }
}
