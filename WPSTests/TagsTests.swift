import XCTest
@testable import WPSKit

/// Kit-level invariants consumed by the shell Tags slice. The shell-owned
/// lifecycle/UI checks remain owner-run because `WPTagService` lives in the app
/// target, while this bundle deliberately links only the provider/kit harness.
final class TagsTests: XCTestCase {
    func testTagsWellKnownIDAndReservedDropOperationAreStable() {
        XCTAssertEqual(WPObjectID.tags.rawValue, "<WP_TAGS>")
        if case .tagObject = DropOperation.tagObject {
            // Reserved kit operation remains available without an API bump.
        } else {
            XCTFail("tagObject drop operation changed")
        }
    }

    func testTagNameNormalizationMatchesProviderMappingContract() {
        XCTAssertEqual(ProviderTagNormalization.normalize("  Café  "), "café")
        XCTAssertEqual(
            ProviderTagNormalization.normalize("Cafe\u{301}"),
            ProviderTagNormalization.normalize("Café"))
        XCTAssertNotEqual(
            ProviderTagNormalization.normalize("café"),
            ProviderTagNormalization.normalize("cafe"))
    }

    func testLegacyTagDescriptorStaysSourceCompatibleWithoutAnAPIBump() {
        // Tags added nothing to the contract; 8 is plan 49's bump for
        // `ProviderCalendarEvent.calendarID`.
        XCTAssertEqual(WPSKitInfo.apiVersion, 9)
        XCTAssertEqual(DetailsColumnDescriptor.tagColumnID, "wps.tags")
        XCTAssertEqual(DetailsColumnDescriptor.tagColumn().title, "Tag")
    }

    // MARK: - Grouping (`30-tag-grouping.md`)

    /// Existing tag rows predate `groupByType`; a synthesized `Codable` would
    /// throw on the missing key for a non-optional `Bool`.
    func testPayloadWithoutGroupByTypeDecodesAsGrouped() throws {
        let legacy: [String: Any] = ["schemaVersion": 1]
        let data = try PropertyListSerialization.data(
            fromPropertyList: legacy, format: .binary, options: 0)
        let payload = try WPTagPayload.decode(data)
        XCTAssertTrue(payload.groupByType)
        XCTAssertNil(payload.lastUsedAt)

        var off = WPTagPayload()
        off.groupByType = false
        XCTAssertFalse(try WPTagPayload.decode(off.encoded()).groupByType)
    }

    func testGroupURIRoundTripsAwkwardRecordIDsAndClassNames() {
        let cases: [(String, String?)] = [
            ("plain-record", "org.wps.people.person"),
            ("record/with/slashes", "Weird Class/Name"),
            ("record with spaces & %", nil),
            ("emoji-🏷", "org.wps.fs.file"),
        ]
        for (recordID, className) in cases {
            let uri = WPTagGroupURI.uri(tagRecordID: recordID, memberClassName: className)
            let parsed = WPTagGroupURI.parse(uri)
            XCTAssertEqual(parsed?.tagRecordID, recordID, uri.rawValue)
            XCTAssertEqual(parsed?.memberClassName, className, uri.rawValue)
        }
    }

    /// The Unresolved bucket is a distinct path segment, not a reserved class
    /// name, so a provider class genuinely named "unresolved" cannot collide.
    func testUnresolvedSegmentDoesNotCollideWithAClassNamedUnresolved() {
        let unresolved = WPTagGroupURI.uri(tagRecordID: "t1", memberClassName: nil)
        let realClass = WPTagGroupURI.uri(tagRecordID: "t1", memberClassName: "unresolved")
        XCTAssertNotEqual(unresolved, realClass)
        XCTAssertNil(WPTagGroupURI.parse(unresolved)?.memberClassName)
        XCTAssertEqual(WPTagGroupURI.parse(realClass)?.memberClassName, "unresolved")
    }

    func testNonGroupURIsAreRejected() {
        for raw in [
            "wps://abstract/t1", "wpstag://group/", "wpstag://group//class/x",
            "wpstag://group/t1", "wpstag://group/t1/bogus", "wpstag://group/t1/class",
            "wpstag://group/t1/class/", "wpstag://other/t1/class/x",
        ] {
            XCTAssertNil(WPTagGroupURI.parse(ObjectURI(raw)), raw)
        }
    }

    func testBucketsSortByDisplayNameWithUnresolvedLastAndSingletonsKept() {
        let classified: [(member: String, className: String?)] = [
            ("m1", "msg"), ("p1", "person"), ("m2", "msg"),
            ("u1", nil), ("f1", "file"), ("u2", nil),
        ]
        let names = ["msg": "Messages", "person": "People", "file": "Data Files"]
        let buckets = WPTagGrouping.buckets(classified) { names[$0] ?? $0 }

        XCTAssertEqual(
            buckets.map(\.displayName), ["Data Files", "Messages", "People", "Unresolved"])
        XCTAssertEqual(buckets.map(\.className), ["file", "msg", "person", nil])
        XCTAssertEqual(buckets[0].members, ["f1"])          // singletons get a group too
        XCTAssertEqual(buckets[1].members, ["m1", "m2"])    // membership order preserved
        XCTAssertEqual(buckets[3].members, ["u1", "u2"])
    }

    func testBucketsOmitUnresolvedWhenEveryMemberIsClassified() {
        let buckets = WPTagGrouping.buckets([(member: 1, className: "a")]) { $0 }
        XCTAssertEqual(buckets.count, 1)
        XCTAssertNotNil(buckets[0].className)
    }

    func testPluralizationCoversTheRegisteredClassDisplayNames() {
        let expected = [
            "Person": "People",           // irregular
            "Message": "Messages",
            "Data File": "Data Files",    // only the last word inflects
            "Notion Row": "Notion Rows",
            "Job History": "Job Histories",
            "My Jobs": "My Jobs",         // already plural
            "Galerie": "Galeries",
            "Photo": "Photos",
            "Ticket": "Tickets",
            "Bookmark": "Bookmarks",
            "Remote File": "Remote Files",
            "Calendar Event": "Calendar Events",
            "Patch": "Patches",
            "Box": "Boxes",
            "Day": "Days",                // vowel before y
        ]
        for (singular, plural) in expected {
            XCTAssertEqual(WPSClassNamePlural.pluralize(singular), plural, singular)
        }
    }
}
