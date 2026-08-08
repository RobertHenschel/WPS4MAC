import Foundation
import XCTest
@testable import WPSKit

/// The kit half of `48-universal-created-updated.md`: the coalescing accessor,
/// the INI-store stamps, and the snapshot round-trip.
///
/// Helpers are `private` — `WPSTests` is one module, and a bare top-level name
/// here collides with another suite's (the `nilIfBlank` lesson).

private let universalDatesProviderID = "org.wps.test.universal-dates"

private final class DatedTestObject: WPObject, @unchecked Sendable {
    init(createdAt: Date?, updatedAt: Date? = nil, handle: WPHandle? = nil) {
        super.init(
            uri: ObjectURI("universal-dates://object"),
            className: "DatedTestObject",
            providerID: universalDatesProviderID,
            title: "Dated",
            capabilities: [.open],
            handle: handle,
            createdAt: createdAt,
            updatedAt: updatedAt)
    }
}

private final class DatedTestFile: WPDataFile, @unchecked Sendable {
    init(url: URL, createdAt: Date?, updatedAt: Date?) {
        super.init(
            fileURL: url,
            className: "DatedTestFile",
            providerID: universalDatesProviderID,
            title: url.lastPathComponent,
            capabilities: [.open],
            createdAt: createdAt,
            updatedAt: updatedAt)
    }
}

private func universalDatesEnvelope(title: String) -> WPAbstractStateEnvelope {
    WPAbstractStateEnvelope(title: title, providerPayload: Data([1, 2, 3]))
}

final class UniversalDatesTests: XCTestCase {

    // MARK: - The contract (§3)

    /// The fallback lives in exactly one accessor: an explicit modification date
    /// wins, absence coalesces to `createdAt`, and both-nil stays nil.
    func testUpdatedAtCoalescesToCreatedAtOnlyWhenNoDistinctValueWasPassed() {
        let created = Date(timeIntervalSince1970: 1_000_000)
        let modified = Date(timeIntervalSince1970: 2_000_000)

        let both = DatedTestObject(createdAt: created, updatedAt: modified)
        XCTAssertEqual(both.createdAt, created)
        XCTAssertEqual(both.updatedAt, modified)

        let immutable = DatedTestObject(createdAt: created)
        XCTAssertEqual(immutable.createdAt, created)
        XCTAssertEqual(
            immutable.updatedAt, created,
            "an immutable object last changed when it came into existence")

        let undated = DatedTestObject(createdAt: nil)
        XCTAssertNil(undated.createdAt)
        XCTAssertNil(undated.updatedAt)
    }

    /// `createdAt` never falls back **sideways**. A filesystem with no birthtime
    /// (FAT, some SMB) has a real Updated and an honestly unknown Created; the
    /// Created column must say "—" rather than repeat the modification date.
    func testCreatedAtNeverFallsBackToTheModificationDate() {
        let modified = Date(timeIntervalSince1970: 3_000_000)
        let file = DatedTestFile(
            url: URL(fileURLWithPath: "/tmp/universal-dates-no-birthtime"),
            createdAt: nil, updatedAt: modified)
        XCTAssertNil(file.createdAt)
        XCTAssertEqual(file.updatedAt, modified)
    }

    /// Every pre-plan-48 construction still compiles and produces two nils, which
    /// is what makes the whole feature additive.
    func testDefaultConstructionIsUndated() {
        let plain = WPObject(
            uri: ObjectURI("universal-dates://plain"),
            className: "Plain",
            providerID: universalDatesProviderID,
            title: "Plain",
            capabilities: [])
        XCTAssertNil(plain.createdAt)
        XCTAssertNil(plain.updatedAt)
    }

    // MARK: - The INI store (§4.2)

    func testCreateStampsCreatedAtAndLeavesUpdatedAtNil() async throws {
        let store = try WPINIStore(inMemory: true)
        let before = Date()
        let created = try await store.createAbstract(
            className: "org.wps.tests.dated",
            locationHandle: nil,
            state: universalDatesEnvelope(title: "Fresh"))
        let after = Date()

        let record = try await store.abstractRecord(withID: created.record.recordID)
        let createdAt = try XCTUnwrap(record?.createdAt)
        XCTAssertGreaterThanOrEqual(createdAt.timeIntervalSince1970,
                                    before.timeIntervalSince1970 - 1)
        XCTAssertLessThanOrEqual(createdAt.timeIntervalSince1970,
                                 after.timeIntervalSince1970 + 1)
        XCTAssertNil(
            record?.updatedAt,
            "updated_at stays NULL on create — WPObject.updatedAt coalesces")
        // The returned record carries the same stamp the row does, so a caller
        // never has to re-read to learn it — to the millisecond the ISO 8601
        // text preserves, which is all a displayed date can mean.
        let returned = try XCTUnwrap(created.record.createdAt)
        XCTAssertEqual(
            returned.timeIntervalSince1970, createdAt.timeIntervalSince1970,
            accuracy: 0.001)
    }

    func testPayloadWriteStampsUpdatedAtAndKeepsCreatedAt() async throws {
        let store = try WPINIStore(inMemory: true)
        let created = try await store.createAbstract(
            className: "org.wps.tests.dated",
            locationHandle: nil,
            state: universalDatesEnvelope(title: "First"))
        let originalCreatedAt = try XCTUnwrap(created.record.createdAt)

        var state = universalDatesEnvelope(title: "Renamed")
        state.providerPayload = Data([9])
        try await store.updateAbstractState(
            recordID: created.record.recordID, state: state)

        let record = try await store.abstractRecord(withID: created.record.recordID)
        let keptCreatedAt = try XCTUnwrap(record?.createdAt)
        XCTAssertEqual(
            keptCreatedAt.timeIntervalSince1970,
            originalCreatedAt.timeIntervalSince1970,
            accuracy: 0.01)
        XCTAssertNotNil(record?.updatedAt, "a payload/title write stamps updated_at")
    }

    /// A relocate deliberately stamps nothing — moving an object is not changing
    /// it (`48 §4.2`, `§13`). Do not "fix" this without revisiting the plan.
    func testRelocateDoesNotStampUpdatedAt() async throws {
        let store = try WPINIStore(inMemory: true)
        let created = try await store.createAbstract(
            className: "org.wps.tests.dated",
            locationHandle: nil,
            state: universalDatesEnvelope(title: "Movable"))
        let destination = try await store.insertHandle(
            for: .transient(uri: ObjectURI("universal-dates://folder")))

        try await store.relocateAbstract(
            recordID: created.record.recordID, to: destination)

        let record = try await store.abstractRecord(withID: created.record.recordID)
        XCTAssertEqual(record?.locationHandle, destination)
        XCTAssertNil(record?.updatedAt, "a relocate is not a change to the object")
        XCTAssertNotNil(record?.createdAt)
    }

    /// The no-backfill rule (owner-locked): a row written before the columns
    /// existed reads back as nil, never as the epoch.
    func testPreExistingRowsReadBackAsNilNotEpoch() async throws {
        let store = try WPINIStore(inMemory: true)
        // `saveAbstractRecord` is the compatibility primitive that writes
        // exactly what the record says — here, two NULLs.
        try await store.saveAbstractRecord(WPAbstractRecord(
            recordID: "legacy-row",
            className: "org.wps.tests.dated",
            locationHandle: nil,
            properties: try universalDatesEnvelope(title: "Legacy").encoded()))

        let record = try await store.abstractRecord(withID: "legacy-row")
        XCTAssertNotNil(record)
        XCTAssertNil(record?.createdAt)
        XCTAssertNil(record?.updatedAt)
    }

    /// The migration is idempotent: a second `WPINIStore` over the same file must
    /// not fail on `ALTER TABLE … ADD COLUMN` for a column that already exists.
    func testMigrationIsIdempotentOnReopen() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("wps-universal-dates-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("registry.sqlite")

        let first = try WPINIStore(databaseURL: databaseURL)
        let created = try await first.createAbstract(
            className: "org.wps.tests.dated",
            locationHandle: nil,
            state: universalDatesEnvelope(title: "Persisted"))
        let stamp = try XCTUnwrap(created.record.createdAt)
        await first.close()

        let second = try WPINIStore(databaseURL: databaseURL)
        let record = try await second.abstractRecord(withID: created.record.recordID)
        let reread = try XCTUnwrap(record?.createdAt)
        XCTAssertEqual(
            reread.timeIntervalSince1970, stamp.timeIntervalSince1970,
            accuracy: 0.01,
            "ISO 8601 TEXT round-trips through a reopen")
        await second.close()
    }

    /// The state envelope carries the record's dates but never persists them:
    /// they live in their own columns, and encoding them into `properties` too
    /// would store the same fact twice.
    func testEnvelopeCarriesDatesWithoutPersistingThem() async throws {
        let store = try WPINIStore(inMemory: true)
        let created = try await store.createAbstract(
            className: "org.wps.tests.dated",
            locationHandle: nil,
            state: universalDatesEnvelope(title: "Enveloped"))

        let envelope = try await store.abstractState(withID: created.record.recordID)
        XCTAssertNotNil(envelope?.createdAt)
        XCTAssertNil(envelope?.updatedAt)

        var withDates = universalDatesEnvelope(title: "Enveloped")
        withDates.createdAt = Date(timeIntervalSince1970: 5)
        withDates.updatedAt = Date(timeIntervalSince1970: 6)
        let decoded = try WPAbstractStateEnvelope.decode(
            properties: try withDates.encoded(), className: "org.wps.tests.dated")
        XCTAssertNil(decoded.createdAt)
        XCTAssertNil(decoded.updatedAt)
    }

    // MARK: - Snapshots (§8)

    func testSnapshotCapturesAndRestoresBothDates() async throws {
        let ini = try WPINIStore(inMemory: true)
        let snapshots = WPSnapshotStore(store: ini)
        let handle = WPHandle(rawValue: 4_800)
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let updated = Date(timeIntervalSince1970: 1_700_090_000)

        try await snapshots.capture(
            DatedTestObject(createdAt: created, updatedAt: updated, handle: handle),
            columnIDs: [])

        let snapshot = try await snapshots.snapshot(for: handle)
        let capturedCreated = try XCTUnwrap(snapshot?.createdAt)
        let capturedUpdated = try XCTUnwrap(snapshot?.updatedAt)
        XCTAssertEqual(capturedCreated.timeIntervalSince1970,
                       created.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(capturedUpdated.timeIntervalSince1970,
                       updated.timeIntervalSince1970, accuracy: 0.001)
    }

    /// An undated object must not wipe dates a previous capture knew — the same
    /// discipline the participant derivation uses, and the reason a relaunch does
    /// not un-date a working timeline.
    func testAnUndatedCaptureKeepsThePreviousDates() async throws {
        let ini = try WPINIStore(inMemory: true)
        let snapshots = WPSnapshotStore(store: ini)
        let handle = WPHandle(rawValue: 4_801)
        let created = Date(timeIntervalSince1970: 1_600_000_000)

        try await snapshots.capture(
            DatedTestObject(createdAt: created, handle: handle), columnIDs: [])
        try await snapshots.capture(
            DatedTestObject(createdAt: nil, handle: handle), columnIDs: [])

        let snapshot = try await snapshots.snapshot(for: handle)
        let kept = try XCTUnwrap(snapshot?.createdAt)
        XCTAssertEqual(kept.timeIntervalSince1970,
                       created.timeIntervalSince1970, accuracy: 0.001)
    }

    /// A pre-plan-48 details blob has neither key. It must keep decoding — the
    /// payload's decode failure is silent, so a required field would have emptied
    /// every existing snapshot's details (the `32 §4.1` precedent).
    func testAnOldShapeSnapshotPayloadStillDecodes() async throws {
        let ini = try WPINIStore(inMemory: true)
        let snapshots = WPSnapshotStore(store: ini)
        let handle = WPHandle(rawValue: 4_802)

        // The oldest shape of all: a bare `[String: DetailsValue]` blob, written
        // before the payload wrapper existed.
        let legacy = try PropertyListEncoder().encode(
            ["legacy.subject": DetailsValue.text("Old mail")])
        try await ini.upsertObjectSnapshot(WPStoredObjectSnapshot(
            handle: handle,
            className: "DatedTestObject",
            providerID: universalDatesProviderID,
            title: "Old",
            details: legacy,
            iconPNG: nil,
            capturedAt: Date(timeIntervalSince1970: 1_500_000_000)))

        let snapshot = try await snapshots.snapshot(for: handle)
        XCTAssertEqual(snapshot?.details["legacy.subject"], .text("Old mail"))
        XCTAssertNil(snapshot?.createdAt)
        XCTAssertNil(snapshot?.updatedAt)
    }
}
