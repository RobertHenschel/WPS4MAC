import Foundation
import SQLite3

private let wpsSQLiteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public struct WPAbstractRecord: Sendable, Hashable {
    public let recordID: String
    public let className: String
    public let locationHandle: WPHandle?
    public let properties: Data
    /// When this record was created, or nil for a row written before
    /// `48-universal-created-updated.md`. **Never backfilled** (owner decision,
    /// `48 §4.2`): a pre-existing account, tag, or search folder shows "—" until
    /// it is recreated. Truthful over approximate.
    public let createdAt: Date?
    /// When this record's payload or title was last written, or nil when it has
    /// not been written since the columns were added. A **relocate does not
    /// stamp** — moving an object is not changing it.
    public let updatedAt: Date?

    public init(
        recordID: String,
        className: String,
        locationHandle: WPHandle?,
        properties: Data,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.recordID = recordID
        self.className = className
        self.locationHandle = locationHandle
        self.properties = properties
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum WPSystemObjectInstallationResult: Sendable {
    case installed(record: WPAbstractRecord, handle: WPHandle)
    case alreadyInstalled(record: WPAbstractRecord?, handle: WPHandle?)
}

public struct WPStoredObjectSnapshot: Sendable {
    public let handle: WPHandle
    public let className: String
    public let providerID: String
    public let title: String
    public let details: Data?
    public let iconPNG: Data?
    public let capturedAt: Date

    public init(
        handle: WPHandle,
        className: String,
        providerID: String,
        title: String,
        details: Data?,
        iconPNG: Data?,
        capturedAt: Date
    ) {
        self.handle = handle
        self.className = className
        self.providerID = providerID
        self.title = title
        self.details = details
        self.iconPNG = iconPNG
        self.capturedAt = capturedAt
    }
}

/// SQLite gateway for the OS2.INI/OS2SYS.INI analog. It stores handles,
/// abstract records, and global state only—never filesystem presentation data.
public actor WPINIStore {
    private var database: OpaquePointer?

    public static var defaultDatabaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WPS2")
            .appendingPathComponent("wps-registry.sqlite")
    }

    public init(databaseURL: URL) throws {
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Self.open(path: databaseURL.path, into: &database)
        try Self.migrate(database)
    }

    public init(inMemory: Bool) throws {
        guard inMemory else {
            throw WPSRuntimeError.store("Use init(databaseURL:) for a persistent registry.")
        }
        try Self.open(path: ":memory:", into: &database)
        try Self.migrate(database)
    }

    /// Explicitly closes the registry connection. Production stores normally
    /// live for the process lifetime; persistent reopen tests use this actor-
    /// isolated seam before deleting their temporary database directory.
    public func close() {
        guard let database else { return }
        sqlite3_close(database)
        self.database = nil
    }

    public func handle(for identity: WPIdentity) throws -> WPHandle? {
        // Match on the canonical, bookmark-independent key (`identity.uri`), NOT on
        // full `WPIdentity` equality. Filesystem bookmarks are regenerated every
        // launch, so full-identity equality would treat two mints for the same
        // path as different identities and create duplicate handle rows. Keying on
        // the URI makes `mint(for:)` genuinely idempotent per object (ADR-0008).
        let key = identity.uri
        let rows = try allHandleRows()
        return rows.first(where: { $0.identity.uri == key })?.handle
    }

    public func identity(of handle: WPHandle) throws -> WPIdentity? {
        var result: WPIdentity?
        try query(
            "SELECT identity FROM handles WHERE handle = ?",
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
            },
            row: { statement in
                result = try Self.decodeIdentity(Self.data(at: 0, in: statement))
            })
        return result
    }

    public func handle(forWellKnown id: WPObjectID) throws -> WPHandle? {
        var result: WPHandle?
        try query(
            "SELECT handle FROM handles WHERE well_known_id = ?",
            bind: { statement in
                sqlite3_bind_text(statement, 1, id.rawValue, -1, wpsSQLiteTransient)
            },
            row: { statement in
                result = WPHandle(rawValue: UInt64(bitPattern: sqlite3_column_int64(statement, 0)))
            })
        return result
    }

    public func insertHandle(for identity: WPIdentity) throws -> WPHandle {
        if let existing = try handle(for: identity) { return existing }

        var next = UInt64(1)
        try query(
            "SELECT COALESCE(MAX(handle), 0) + 1 FROM handles",
            bind: { _ in },
            row: { statement in
                next = UInt64(bitPattern: sqlite3_column_int64(statement, 0))
            })
        let handle = WPHandle(rawValue: next)
        let encoded = try Self.encodeIdentity(identity)
        try run(
            "INSERT INTO handles (handle, kind, identity) VALUES (?, ?, ?)",
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
                sqlite3_bind_text(statement, 2, Self.kind(of: identity), -1, wpsSQLiteTransient)
                Self.bind(encoded, at: 3, in: statement)
            })
        return handle
    }

    public func bindWellKnown(_ id: WPObjectID, to handle: WPHandle) throws {
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            try run(
                "UPDATE handles SET well_known_id = NULL WHERE well_known_id = ?",
                bind: { statement in
                    sqlite3_bind_text(statement, 1, id.rawValue, -1, wpsSQLiteTransient)
                })
            try run(
                "UPDATE handles SET well_known_id = ? WHERE handle = ?",
                bind: { statement in
                    sqlite3_bind_text(statement, 1, id.rawValue, -1, wpsSQLiteTransient)
                    sqlite3_bind_int64(statement, 2, Int64(bitPattern: handle.rawValue))
                })
            guard sqlite3_changes(database) == 1 else {
                throw WPSRuntimeError.unknownHandle(handle)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func rebind(_ handle: WPHandle, to identity: WPIdentity) throws {
        let encoded = try Self.encodeIdentity(identity)
        try run(
            "UPDATE handles SET kind = ?, identity = ? WHERE handle = ?",
            bind: { statement in
                sqlite3_bind_text(statement, 1, Self.kind(of: identity), -1, wpsSQLiteTransient)
                Self.bind(encoded, at: 2, in: statement)
                sqlite3_bind_int64(statement, 3, Int64(bitPattern: handle.rawValue))
            })
        guard sqlite3_changes(database) == 1 else {
            throw WPSRuntimeError.unknownHandle(handle)
        }
    }

    public func abstractRecord(withID recordID: String) throws -> WPAbstractRecord? {
        var result: WPAbstractRecord?
        try query(
            """
            SELECT \(Self.abstractRecordColumns)
            FROM abstract_objects WHERE record_id = ?
            """,
            bind: { statement in
                sqlite3_bind_text(statement, 1, recordID, -1, wpsSQLiteTransient)
            },
            row: { statement in
                result = Self.abstractRecord(from: statement)
            })
        return result
    }

    public func abstractRecords(locatedIn handle: WPHandle) throws -> [WPAbstractRecord] {
        var result: [WPAbstractRecord] = []
        try query(
            """
            SELECT \(Self.abstractRecordColumns)
            FROM abstract_objects WHERE location_handle = ? ORDER BY record_id
            """,
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
            },
            row: { statement in
                result.append(Self.abstractRecord(from: statement))
            })
        return result
    }

    /// Every abstract record of one class, wherever it is located.
    ///
    /// Needed because a provider's *configured roots* are located abstracts the
    /// provider itself cannot find: it only ever reads state by record ID
    /// (`ProviderHost.abstractState(for:)`). Search Folders need the whole set —
    /// "every IMAP account", "every Notion database" — to offer scopes
    /// (`37 §8.1`, `§9`). Ordered by record ID so a listing is stable.
    public func abstractRecords(ofClass className: String) throws -> [WPAbstractRecord] {
        var result: [WPAbstractRecord] = []
        try query(
            """
            SELECT \(Self.abstractRecordColumns)
            FROM abstract_objects WHERE class_name = ? ORDER BY record_id
            """,
            bind: { statement in
                sqlite3_bind_text(statement, 1, className, -1, wpsSQLiteTransient)
            },
            row: { statement in
                result.append(Self.abstractRecord(from: statement))
            })
        return result
    }

    public func abstractState(withID recordID: String) throws -> WPAbstractStateEnvelope? {
        guard let record = try abstractRecord(withID: recordID) else { return nil }
        var envelope = try WPAbstractStateEnvelope.decode(
            properties: record.properties,
            className: record.className)
        // The dates come from their own columns, not from the decoded blob
        // (`48 §4.2`), and this is the one place that joins the two halves — so
        // every reader of `ProviderHost.abstractState(for:)` gets them.
        envelope.createdAt = record.createdAt
        envelope.updatedAt = record.updatedAt
        return envelope
    }

    /// Creates the durable record and its abstract-identity handle in one SQLite
    /// transaction. No caller can observe a committed row without its HOBJECT.
    public func createAbstract(
        recordID: String = UUID().uuidString.lowercased(),
        className: String,
        locationHandle: WPHandle?,
        state: WPAbstractStateEnvelope
    ) throws -> (record: WPAbstractRecord, handle: WPHandle) {
        let identity = WPIdentity.abstract(recordID: recordID)
        let properties = try state.encoded()

        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            let handle = try insertHandleWithoutLookup(for: identity)
            // Stamped inside the existing transaction, so no caller can observe
            // a committed row without its creation date (`48 §4.2`).
            // `updated_at` stays NULL: `WPObject.updatedAt` coalesces to
            // `createdAt`, and writing both here would double-encode that rule.
            let record = WPAbstractRecord(
                recordID: recordID,
                className: className,
                locationHandle: locationHandle,
                properties: properties,
                createdAt: Date())
            try insertAbstractRecord(record)
            try execute("COMMIT")
            return (record, handle)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Atomically installs a deterministic abstract system object and remembers
    /// that the installation ran. A present marker never recreates a missing
    /// row, because that absence represents intentional user removal.
    public func installAbstractOnce(
        markerKey: String,
        recordID: String,
        className: String,
        locationHandle: WPHandle?,
        state: WPAbstractStateEnvelope
    ) throws -> WPSystemObjectInstallationResult {
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            if try globalState(forKey: markerKey) != nil {
                let record = try abstractRecord(withID: recordID)
                let handle = try handle(for: .abstract(recordID: recordID))
                try execute("COMMIT")
                return .alreadyInstalled(record: record, handle: handle)
            }

            let identity = WPIdentity.abstract(recordID: recordID)
            let handle = try insertHandleWithoutLookup(for: identity)
            let record = WPAbstractRecord(
                recordID: recordID,
                className: className,
                locationHandle: locationHandle,
                properties: try state.encoded(),
                createdAt: Date())
            try insertAbstractRecord(record)
            try setGlobalState(Data([1]), forKey: markerKey)
            try execute("COMMIT")
            return .installed(record: record, handle: handle)
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func updateAbstractState(
        recordID: String,
        state: WPAbstractStateEnvelope
    ) throws {
        let properties = try state.encoded()
        // The one write that stamps `updated_at`: every payload and title change
        // funnels through here (`WPAbstractObjectService.replaceState`), so a
        // tag rename or an account reconfiguration dates the object (`48 §4.2`).
        try run(
            """
            UPDATE abstract_objects SET properties = ?, updated_at = ?
            WHERE record_id = ?
            """,
            bind: { statement in
                Self.bind(properties, at: 1, in: statement)
                sqlite3_bind_text(
                    statement, 2, Self.isoText(Date()), -1, wpsSQLiteTransient)
                sqlite3_bind_text(statement, 3, recordID, -1, wpsSQLiteTransient)
            })
        guard sqlite3_changes(database) == 1 else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }
    }

    /// Deliberately **does not stamp `updated_at`** (`48 §4.2`): moving an object
    /// to another folder is not changing the object. Cheap, predictable, and
    /// revisable — but do not "fix" it into a stamp without revisiting `48 §13`.
    public func relocateAbstract(recordID: String, to locationHandle: WPHandle?) throws {
        try run(
            "UPDATE abstract_objects SET location_handle = ? WHERE record_id = ?",
            bind: { statement in
                if let locationHandle {
                    sqlite3_bind_int64(
                        statement, 1, Int64(bitPattern: locationHandle.rawValue))
                } else {
                    sqlite3_bind_null(statement, 1)
                }
                sqlite3_bind_text(statement, 2, recordID, -1, wpsSQLiteTransient)
            })
        guard sqlite3_changes(database) == 1 else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }
    }

    /// Removes an abstract row and its mandatory handle atomically. Any
    /// well-known alias on that handle is removed with the handle row.
    public func deleteAbstract(recordID: String) throws {
        let identity = WPIdentity.abstract(recordID: recordID)
        guard let handle = try handle(for: identity) else {
            throw WPSRuntimeError.abstractRecordNotFound(recordID)
        }

        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            try run(
                "DELETE FROM object_snapshots WHERE handle = ?",
                bind: { statement in
                    sqlite3_bind_int64(
                        statement, 1, Int64(bitPattern: handle.rawValue))
                })
            try run(
                "DELETE FROM abstract_objects WHERE record_id = ?",
                bind: { statement in
                    sqlite3_bind_text(statement, 1, recordID, -1, wpsSQLiteTransient)
                })
            guard sqlite3_changes(database) == 1 else {
                throw WPSRuntimeError.abstractRecordNotFound(recordID)
            }
            try run(
                "DELETE FROM handles WHERE handle = ?",
                bind: { statement in
                    sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
                })
            guard sqlite3_changes(database) == 1 else {
                throw WPSRuntimeError.unknownHandle(handle)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    public func abstractRecordCount() throws -> Int {
        try scalarCount("SELECT COUNT(*) FROM abstract_objects")
    }

    public func handleCount() throws -> Int {
        try scalarCount("SELECT COUNT(*) FROM handles")
    }

    public func objectSnapshot(for handle: WPHandle) throws -> WPStoredObjectSnapshot? {
        var result: WPStoredObjectSnapshot?
        try query(
            """
            SELECT handle, class_name, provider_id, title, details, icon, captured_at
            FROM object_snapshots WHERE handle = ?
            """,
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
            },
            row: { statement in
                let details = sqlite3_column_type(statement, 4) == SQLITE_NULL
                    ? nil : Self.data(at: 4, in: statement)
                let icon = sqlite3_column_type(statement, 5) == SQLITE_NULL
                    ? nil : Self.data(at: 5, in: statement)
                let capturedText = String(cString: sqlite3_column_text(statement, 6))
                result = WPStoredObjectSnapshot(
                    handle: WPHandle(
                        rawValue: UInt64(bitPattern: sqlite3_column_int64(statement, 0))),
                    className: String(cString: sqlite3_column_text(statement, 1)),
                    providerID: String(cString: sqlite3_column_text(statement, 2)),
                    title: String(cString: sqlite3_column_text(statement, 3)),
                    details: details,
                    iconPNG: icon,
                    capturedAt: Date(
                        timeIntervalSince1970: Double(capturedText) ?? 0))
            })
        return result
    }

    public func upsertObjectSnapshot(_ snapshot: WPStoredObjectSnapshot) throws {
        try upsertObjectSnapshotRow(snapshot)
    }

    /// Commits one runtime enumeration's snapshot refresh as a single local
    /// transaction. This keeps large referenced-object containers cheap while
    /// preserving the newest-observation-wins behavior of individual upserts.
    public func upsertObjectSnapshots(_ snapshots: [WPStoredObjectSnapshot]) throws {
        guard !snapshots.isEmpty else { return }
        try execute("BEGIN IMMEDIATE TRANSACTION")
        do {
            for snapshot in snapshots {
                try upsertObjectSnapshotRow(snapshot)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func upsertObjectSnapshotRow(_ snapshot: WPStoredObjectSnapshot) throws {
        try run(
            """
            INSERT INTO object_snapshots
              (handle, class_name, provider_id, title, details, icon, captured_at)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(handle) DO UPDATE SET
              class_name = excluded.class_name,
              provider_id = excluded.provider_id,
              title = excluded.title,
              details = excluded.details,
              icon = excluded.icon,
              captured_at = excluded.captured_at
            """,
            bind: { statement in
                sqlite3_bind_int64(
                    statement, 1, Int64(bitPattern: snapshot.handle.rawValue))
                sqlite3_bind_text(
                    statement, 2, snapshot.className, -1, wpsSQLiteTransient)
                sqlite3_bind_text(
                    statement, 3, snapshot.providerID, -1, wpsSQLiteTransient)
                sqlite3_bind_text(
                    statement, 4, snapshot.title, -1, wpsSQLiteTransient)
                if let details = snapshot.details {
                    Self.bind(details, at: 5, in: statement)
                } else {
                    sqlite3_bind_null(statement, 5)
                }
                if let iconPNG = snapshot.iconPNG {
                    Self.bind(iconPNG, at: 6, in: statement)
                } else {
                    sqlite3_bind_null(statement, 6)
                }
                sqlite3_bind_text(
                    statement, 7,
                    String(snapshot.capturedAt.timeIntervalSince1970),
                    -1, wpsSQLiteTransient)
            })
    }

    public func deleteObjectSnapshot(for handle: WPHandle) throws {
        try run(
            "DELETE FROM object_snapshots WHERE handle = ?",
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
            })
    }

    public func objectSnapshotCount() throws -> Int {
        try scalarCount("SELECT COUNT(*) FROM object_snapshots")
    }

    /// Compatibility/test primitive for records written before the lifecycle
    /// service existed. Production creation must use `createAbstract`.
    func saveAbstractRecord(_ record: WPAbstractRecord) throws {
        try run(
            """
            INSERT INTO abstract_objects
              (record_id, class_name, location_handle, properties, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(record_id) DO UPDATE SET
              class_name = excluded.class_name,
              location_handle = excluded.location_handle,
              properties = excluded.properties,
              created_at = excluded.created_at,
              updated_at = excluded.updated_at
            """,
            bind: { statement in
                sqlite3_bind_text(statement, 1, record.recordID, -1, wpsSQLiteTransient)
                sqlite3_bind_text(statement, 2, record.className, -1, wpsSQLiteTransient)
                if let handle = record.locationHandle {
                    sqlite3_bind_int64(statement, 3, Int64(bitPattern: handle.rawValue))
                } else {
                    sqlite3_bind_null(statement, 3)
                }
                Self.bind(record.properties, at: 4, in: statement)
                // A compatibility primitive writes exactly what the record says,
                // nil included — which is how a test sets up a pre-plan-48 row
                // whose dates are genuinely NULL.
                Self.bindISODate(record.createdAt, at: 5, in: statement)
                Self.bindISODate(record.updatedAt, at: 6, in: statement)
            })
    }

    public func globalState(forKey key: String) throws -> Data? {
        var result: Data?
        try query(
            "SELECT value FROM global_state WHERE key = ?",
            bind: { statement in
                sqlite3_bind_text(statement, 1, key, -1, wpsSQLiteTransient)
            },
            row: { statement in
                result = Self.data(at: 0, in: statement)
            })
        return result
    }

    public func setGlobalState(_ value: Data, forKey key: String) throws {
        try run(
            """
            INSERT INTO global_state (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            bind: { statement in
                sqlite3_bind_text(statement, 1, key, -1, wpsSQLiteTransient)
                Self.bind(value, at: 2, in: statement)
            })
    }

    /// The per-provider Details-column registry (`32-tag-suggestion-rules.md
    /// §7`). Before this table the registry lived only in
    /// `WPSnapshotStore`'s memory, so a provider's columns were unknown until
    /// one of its containers had been enumerated *this session* — which the
    /// tag rules editor cannot work with, and which also left the first
    /// enumeration of a launch capturing an incomplete details set. The blob
    /// is an encoded `[WPSnapshotColumn]`; the store never decodes it.
    public func providerColumns(for providerID: String) throws -> Data? {
        var result: Data?
        try query(
            "SELECT columns FROM provider_columns WHERE provider_id = ?",
            bind: { statement in
                sqlite3_bind_text(statement, 1, providerID, -1, wpsSQLiteTransient)
            },
            row: { statement in
                result = Self.data(at: 0, in: statement)
            })
        return result
    }

    public func setProviderColumns(_ value: Data, for providerID: String) throws {
        try run(
            """
            INSERT INTO provider_columns (provider_id, columns) VALUES (?, ?)
            ON CONFLICT(provider_id) DO UPDATE SET columns = excluded.columns
            """,
            bind: { statement in
                sqlite3_bind_text(statement, 1, providerID, -1, wpsSQLiteTransient)
                Self.bind(value, at: 2, in: statement)
            })
    }

    public func allProviderColumns() throws -> [String: Data] {
        var result: [String: Data] = [:]
        try query(
            "SELECT provider_id, columns FROM provider_columns",
            bind: { _ in },
            row: { statement in
                let providerID = String(cString: sqlite3_column_text(statement, 0))
                result[providerID] = Self.data(at: 1, in: statement)
            })
        return result
    }

    /// The OS/2 `PM_Workplace:FolderPos` analog, keyed by the transient
    /// container's HOBJECT rather than a filesystem path or record id (§4 of
    /// doc 04). The blob is an opaque `FolderEA`; the store never decodes it.
    /// A row exists only after a user has customized that transient container.
    public func transientPresentation(forHandle handle: WPHandle) throws -> Data? {
        var result: Data?
        try query(
            "SELECT presentation FROM transient_presentation WHERE handle = ?",
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
            },
            row: { statement in
                result = Self.data(at: 0, in: statement)
            })
        return result
    }

    public func setTransientPresentation(_ value: Data, forHandle handle: WPHandle) throws {
        try run(
            """
            INSERT INTO transient_presentation (handle, presentation) VALUES (?, ?)
            ON CONFLICT(handle) DO UPDATE SET presentation = excluded.presentation
            """,
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
                Self.bind(value, at: 2, in: statement)
            })
    }

    public func clearTransientPresentation(forHandle handle: WPHandle) throws {
        try run(
            "DELETE FROM transient_presentation WHERE handle = ?",
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
            })
    }

    private struct HandleRow {
        let handle: WPHandle
        let identity: WPIdentity
    }

    private func allHandleRows() throws -> [HandleRow] {
        var result: [HandleRow] = []
        try query(
            "SELECT handle, identity FROM handles",
            bind: { _ in },
            row: { statement in
                result.append(HandleRow(
                    handle: WPHandle(
                        rawValue: UInt64(bitPattern: sqlite3_column_int64(statement, 0))),
                    identity: try Self.decodeIdentity(Self.data(at: 1, in: statement))))
            })
        return result
    }

    private func insertHandleWithoutLookup(for identity: WPIdentity) throws -> WPHandle {
        var next = UInt64(1)
        try query(
            "SELECT COALESCE(MAX(handle), 0) + 1 FROM handles",
            bind: { _ in },
            row: { statement in
                next = UInt64(bitPattern: sqlite3_column_int64(statement, 0))
            })
        let handle = WPHandle(rawValue: next)
        let encoded = try Self.encodeIdentity(identity)
        try run(
            "INSERT INTO handles (handle, kind, identity) VALUES (?, ?, ?)",
            bind: { statement in
                sqlite3_bind_int64(statement, 1, Int64(bitPattern: handle.rawValue))
                sqlite3_bind_text(
                    statement, 2, Self.kind(of: identity), -1, wpsSQLiteTransient)
                Self.bind(encoded, at: 3, in: statement)
            })
        return handle
    }

    private func insertAbstractRecord(_ record: WPAbstractRecord) throws {
        try run(
            """
            INSERT INTO abstract_objects
              (record_id, class_name, location_handle, properties, created_at, updated_at)
            VALUES (?, ?, ?, ?, ?, ?)
            """,
            bind: { statement in
                sqlite3_bind_text(statement, 1, record.recordID, -1, wpsSQLiteTransient)
                sqlite3_bind_text(statement, 2, record.className, -1, wpsSQLiteTransient)
                if let handle = record.locationHandle {
                    sqlite3_bind_int64(statement, 3, Int64(bitPattern: handle.rawValue))
                } else {
                    sqlite3_bind_null(statement, 3)
                }
                Self.bind(record.properties, at: 4, in: statement)
                Self.bindISODate(record.createdAt, at: 5, in: statement)
                Self.bindISODate(record.updatedAt, at: 6, in: statement)
            })
    }

    private func scalarCount(_ sql: String) throws -> Int {
        var result = 0
        try query(sql, bind: { _ in }, row: { statement in
            result = Int(sqlite3_column_int64(statement, 0))
        })
        return result
    }

    private static func open(path: String, into database: inout OpaquePointer?) throws {
        guard sqlite3_open(path, &database) == SQLITE_OK else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) }
                ?? "unknown SQLite error"
            sqlite3_close(database)
            database = nil
            throw WPSRuntimeError.store("Could not open WPS registry: \(message)")
        }
        sqlite3_busy_timeout(database, 2_000)
        sqlite3_exec(database, "PRAGMA foreign_keys = ON", nil, nil, nil)
    }

    private static func migrate(_ database: OpaquePointer?) throws {
        let sql = """
        CREATE TABLE IF NOT EXISTS handles (
            handle INTEGER PRIMARY KEY,
            kind TEXT NOT NULL,
            identity BLOB NOT NULL,
            well_known_id TEXT
        );
        CREATE UNIQUE INDEX IF NOT EXISTS handles_wellknown
            ON handles(well_known_id) WHERE well_known_id IS NOT NULL;
        CREATE TABLE IF NOT EXISTS abstract_objects (
            record_id TEXT PRIMARY KEY,
            class_name TEXT NOT NULL,
            location_handle INTEGER,
            properties BLOB NOT NULL,
            FOREIGN KEY(location_handle) REFERENCES handles(handle)
        );
        CREATE INDEX IF NOT EXISTS abstract_by_location
            ON abstract_objects(location_handle);
        CREATE TABLE IF NOT EXISTS global_state (
            key TEXT PRIMARY KEY,
            value BLOB NOT NULL
        );
        CREATE TABLE IF NOT EXISTS transient_presentation (
            handle INTEGER PRIMARY KEY,
            presentation BLOB NOT NULL,
            FOREIGN KEY(handle) REFERENCES handles(handle)
        );
        CREATE TABLE IF NOT EXISTS object_snapshots (
            handle INTEGER PRIMARY KEY,
            class_name TEXT NOT NULL,
            provider_id TEXT NOT NULL,
            title TEXT NOT NULL,
            details BLOB,
            icon BLOB,
            captured_at TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS provider_columns (
            provider_id TEXT PRIMARY KEY,
            columns BLOB NOT NULL
        );
        """
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) }
                ?? "unknown SQLite error"
            sqlite3_free(errorMessage)
            throw WPSRuntimeError.store("Could not migrate WPS registry: \(message)")
        }
        try addAbstractDateColumns(database)
    }

    /// The two universal-date columns (`48 §4.2`). Everything above is
    /// `CREATE TABLE IF NOT EXISTS`, which cannot add a column to a table that
    /// already exists, and `ALTER TABLE … ADD COLUMN` is an error when the
    /// column is already there — so the existence check is the migration.
    ///
    /// ISO 8601 TEXT, and a NULL reads back as **nil**, never as the epoch:
    /// existing rows are deliberately not backfilled.
    private static func addAbstractDateColumns(_ database: OpaquePointer?) throws {
        var existing = Set<String>()
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(
            database, "PRAGMA table_info(abstract_objects)", -1, &statement, nil) == SQLITE_OK
        else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) }
                ?? "unknown SQLite error"
            throw WPSRuntimeError.store("Could not inspect WPS registry: \(message)")
        }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let name = sqlite3_column_text(statement, 1) else { continue }
            existing.insert(String(cString: name))
        }

        for column in ["created_at", "updated_at"] where !existing.contains(column) {
            var errorMessage: UnsafeMutablePointer<CChar>?
            let sql = "ALTER TABLE abstract_objects ADD COLUMN \(column) TEXT"
            guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
                let message = errorMessage.map { String(cString: $0) }
                    ?? "unknown SQLite error"
                sqlite3_free(errorMessage)
                throw WPSRuntimeError.store(
                    "Could not add abstract_objects.\(column): \(message)")
            }
        }
    }

    private func execute(_ sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(database, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? lastError
            sqlite3_free(errorMessage)
            throw WPSRuntimeError.store(message)
        }
    }

    private func run(
        _ sql: String,
        bind: (OpaquePointer?) throws -> Void
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw WPSRuntimeError.store(lastError)
        }
        defer { sqlite3_finalize(statement) }
        try bind(statement)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw WPSRuntimeError.store(lastError)
        }
    }

    private func query(
        _ sql: String,
        bind: (OpaquePointer?) throws -> Void,
        row: (OpaquePointer?) throws -> Void
    ) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            throw WPSRuntimeError.store(lastError)
        }
        defer { sqlite3_finalize(statement) }
        try bind(statement)
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                try row(statement)
            case SQLITE_DONE:
                return
            default:
                throw WPSRuntimeError.store(lastError)
            }
        }
    }

    private var lastError: String {
        database.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown SQLite error"
    }

    private static func kind(of identity: WPIdentity) -> String {
        switch identity {
        case .fileSystem: return "fileSystem"
        case .abstract: return "abstract"
        case .transient: return "transient"
        }
    }

    private static func encodeIdentity(_ identity: WPIdentity) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(identity)
    }

    private static func decodeIdentity(_ data: Data) throws -> WPIdentity {
        do {
            return try PropertyListDecoder().decode(WPIdentity.self, from: data)
        } catch {
            throw WPSRuntimeError.invalidStoredIdentity
        }
    }

    private static func bind(_ data: Data, at index: Int32, in statement: OpaquePointer?) {
        _ = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, index, bytes.baseAddress, Int32(data.count), wpsSQLiteTransient)
        }
    }

    private static func bindISODate(
        _ date: Date?, at index: Int32, in statement: OpaquePointer?
    ) {
        guard let date else {
            sqlite3_bind_null(statement, index)
            return
        }
        sqlite3_bind_text(statement, index, isoText(date), -1, wpsSQLiteTransient)
    }

    private static func data(at index: Int32, in statement: OpaquePointer?) -> Data {
        guard let bytes = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
    }

    private static func abstractRecord(from statement: OpaquePointer?) -> WPAbstractRecord {
        let location: WPHandle?
        if sqlite3_column_type(statement, 2) == SQLITE_NULL {
            location = nil
        } else {
            location = WPHandle(
                rawValue: UInt64(bitPattern: sqlite3_column_int64(statement, 2)))
        }
        return WPAbstractRecord(
            recordID: String(cString: sqlite3_column_text(statement, 0)),
            className: String(cString: sqlite3_column_text(statement, 1)),
            locationHandle: location,
            properties: data(at: 3, in: statement),
            createdAt: isoDate(at: 4, in: statement),
            updatedAt: isoDate(at: 5, in: statement))
    }

    /// The column list every abstract-record read shares, so the four fixed
    /// indices and the two date indices `abstractRecord(from:)` expects can
    /// never drift apart across the three queries that build a record.
    private static let abstractRecordColumns =
        "record_id, class_name, location_handle, properties, created_at, updated_at"

    /// Formatters are built per call, never cached in a `static let`: neither
    /// `ISO8601DateFormatter` nor `DateFormatter` is `Sendable`, and this actor
    /// is reachable from every provider (LEARNINGS, the RT/People precedent).
    /// Fractional seconds are included so a stamp round-trips at the precision
    /// a same-millisecond create-then-read test can assert on.
    static func isoText(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// A NULL column, an empty string, or text this build cannot parse all read
    /// back as **nil** — the no-backfill rule means "unknown", never epoch zero.
    static func isoDate(_ text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        return ISO8601DateFormatter().date(from: text)
    }

    private static func isoDate(at index: Int32, in statement: OpaquePointer?) -> Date? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, index)
        else { return nil }
        return isoDate(String(cString: text))
    }
}
