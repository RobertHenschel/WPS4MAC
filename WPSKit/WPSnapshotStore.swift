import AppKit
import Foundation

/// A shell-owned, display-only last-known picture of a handle-bearing object.
/// Providers never read this type or use it to answer existence/enumeration.
public struct WPSnapshot: Codable, Hashable, Sendable {
    public let handle: WPHandle
    public let className: String
    public let providerID: String
    public let title: String
    public let details: [String: DetailsValue]
    public let columns: [WPSnapshotColumn]
    /// Everyone involved in the object at capture time (`41 §6`). Captured
    /// because `WPShadow.addressPills`/`participants` forward to the *target*
    /// and answer nil while it is unresolved — without this the Timeline's
    /// People panel could not render offline. Empty on every snapshot written
    /// before plan 41; it fills in on the next capture.
    public let participants: [WPParticipant]
    /// The object's own universal dates at capture time (`48 §8`) — **not**
    /// `capturedAt`, which is when this row was written. Captured so a tag
    /// window and the plan-41 timeline are dated offline, where the shadow's
    /// target is not there to ask. nil on every snapshot written before plan 48;
    /// it fills in on the next capture, and the timeline's old heuristic covers
    /// the interval.
    public let createdAt: Date?
    public let updatedAt: Date?
    public let iconPNG: Data?
    public let capturedAt: Date

    public init(
        handle: WPHandle,
        className: String,
        providerID: String,
        title: String,
        details: [String: DetailsValue] = [:],
        columns: [WPSnapshotColumn] = [],
        participants: [WPParticipant] = [],
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        iconPNG: Data? = nil,
        capturedAt: Date = Date()
    ) {
        self.handle = handle
        self.className = className
        self.providerID = providerID
        self.title = title
        self.details = details
        self.columns = columns
        self.participants = participants
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.iconPNG = iconPNG
        self.capturedAt = capturedAt
    }

    public var icon: NSImage? {
        iconPNG.flatMap(NSImage.init(data:))
    }
}

public struct WPSnapshotColumn: Codable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let kind: DetailsValueKind
    public let defaultWidth: Double
    public let visibleByDefault: Bool
    /// Both flags round-trip because two different consumers need them out of
    /// a *persisted* column rather than a live descriptor
    /// (`32-tag-suggestion-rules.md §4.1`): the affinity evaluator reads
    /// `multiValue` from a member's snapshot, and the cross-provider column
    /// aggregation rebuilds descriptors from snapshots, where dropping
    /// `internalOnly` would leak an internal column into Add Column menus.
    public let internalOnly: Bool
    public let multiValue: Bool

    public init(_ descriptor: DetailsColumnDescriptor) {
        id = descriptor.id
        title = descriptor.title
        kind = descriptor.kind
        defaultWidth = Double(descriptor.defaultWidth)
        visibleByDefault = descriptor.visibleByDefault
        internalOnly = descriptor.internalOnly
        multiValue = descriptor.multiValue
    }

    /// Hand-written for the same reason `WPTagPayload`'s is: a synthesized
    /// `Codable` fails outright on a missing key, and these columns are
    /// persisted *inside* the snapshot details blob, whose decode failure
    /// degrades silently to "no cached details". Adding the two flags with a
    /// synthesized decode would therefore have emptied every pre-existing
    /// snapshot's details with no error anywhere (`32 §4.1`).
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        kind = try values.decode(DetailsValueKind.self, forKey: .kind)
        defaultWidth = try values.decode(Double.self, forKey: .defaultWidth)
        visibleByDefault = try values.decode(Bool.self, forKey: .visibleByDefault)
        internalOnly = try values.decodeIfPresent(Bool.self, forKey: .internalOnly) ?? false
        multiValue = try values.decodeIfPresent(Bool.self, forKey: .multiValue) ?? false
    }

    public var descriptor: DetailsColumnDescriptor {
        DetailsColumnDescriptor(
            id: id,
            title: title,
            kind: kind,
            defaultWidth: CGFloat(defaultWidth),
            visibleByDefault: visibleByDefault,
            internalOnly: internalOnly,
            multiValue: multiValue)
    }
}

private struct WPSnapshotDetailsPayload: Codable {
    let values: [String: DetailsValue]
    let columns: [WPSnapshotColumn]
    /// Optional so an old blob still decodes: the synthesized `Codable` uses
    /// `decodeIfPresent` for an optional property, and this blob's decode
    /// failure degrades silently to "no cached details" — which would have
    /// emptied every pre-existing snapshot had the field been required
    /// (the `32 §4.1` precedent, `41 §6`).
    let participants: [WPParticipant]?
    /// The object's universal dates (`48 §8`), optional for exactly the reason
    /// `participants` is: a pre-plan-48 blob has neither key, and this payload's
    /// decode failure is silent. They ride in the blob rather than in two more
    /// `object_snapshots` columns because the blob already has the tolerant
    /// codec, so no second SQL migration is needed for a display cache.
    let createdAt: Date?
    let updatedAt: Date?
}

/// Typed facade over the snapshot rows in the registry SQLite database.
///
/// Capture is intentionally scoped by the caller supplying an existing handle.
/// This service never mints one. Runtime enumeration passes only
/// `object.handle`; shadow resolution passes its already-durable target handle.
public actor WPSnapshotStore {
    public static let maximumIconBytes = 256 * 1024
    public static let capturedIconSize: CGFloat = 64

    private let store: WPINIStore
    private var knownColumnsByProvider: [String: [WPSnapshotColumn]] = [:]
    /// The registry is persisted (`32 §7`) and loaded once, lazily, on first
    /// use. Loading it eagerly in `init` is not possible — this is an actor
    /// over an async store — and a launch that never touches columns should
    /// not pay for the read.
    private var didLoadPersistedColumns = false

    public init(store: WPINIStore) {
        self.store = store
    }

    private func loadPersistedColumnsIfNeeded() async {
        guard !didLoadPersistedColumns else { return }
        didLoadPersistedColumns = true
        guard let rows = try? await store.allProviderColumns() else { return }
        let decoder = PropertyListDecoder()
        for (providerID, blob) in rows {
            guard knownColumnsByProvider[providerID] == nil,
                  let columns = try? decoder.decode([WPSnapshotColumn].self, from: blob)
            else { continue }
            knownColumnsByProvider[providerID] = columns
        }
    }

    /// Every column this provider has ever declared, across every container of
    /// its that has been enumerated — the union, not a per-class set (`32 §7`).
    /// The tag rules editor is the consumer; it is the only class-independent
    /// record of a provider's column universe the shell has.
    public func columns(for providerID: String) async -> [WPSnapshotColumn] {
        await loadPersistedColumnsIfNeeded()
        return knownColumnsByProvider[providerID] ?? []
    }

    /// Writes only when the set actually changed: `register` runs on every
    /// enumeration, and the steady state is "nothing new".
    private func persistColumns(for providerID: String) async {
        guard let columns = knownColumnsByProvider[providerID],
              let blob = try? PropertyListEncoder().encode(columns)
        else { return }
        // Best-effort, like snapshot capture itself: the registry is a cache
        // that rebuilds from the next enumeration, never a system of record.
        try? await store.setProviderColumns(blob, for: providerID)
    }

    public func snapshot(for handle: WPHandle) async throws -> WPSnapshot? {
        guard let row = try await store.objectSnapshot(for: handle) else { return nil }
        let decoded = Self.decodedDetails(row.details)
        return WPSnapshot(
            handle: row.handle,
            className: row.className,
            providerID: row.providerID,
            title: row.title,
            details: decoded.values,
            columns: decoded.columns,
            participants: decoded.participants,
            createdAt: decoded.createdAt,
            updatedAt: decoded.updatedAt,
            iconPNG: row.iconPNG,
            capturedAt: row.capturedAt)
    }

    /// The snapshot table is a display cache, never a system of record, so an
    /// unreadable payload degrades to "no cached details" instead of becoming an
    /// error. Anything else lets a blob this build cannot parse—an encoding from
    /// an earlier build, a truncated write—fail the enumeration or the awaken
    /// that only meant to refresh the row. The next capture overwrites it.
    private static func decodedDetails(
        _ data: Data?
    ) -> (values: [String: DetailsValue], columns: [WPSnapshotColumn],
          participants: [WPParticipant], createdAt: Date?, updatedAt: Date?)
    {
        guard let data else { return ([:], [], [], nil, nil) }
        if let payload = try? PropertyListDecoder().decode(
            WPSnapshotDetailsPayload.self, from: data)
        {
            return (
                payload.values, payload.columns, payload.participants ?? [],
                payload.createdAt, payload.updatedAt)
        }
        if let values = try? PropertyListDecoder().decode(
            [String: DetailsValue].self, from: data)
        {
            return (values, [], [], nil, nil)
        }
        return ([:], [], [], nil, nil)
    }

    public func capture(
        _ object: WPObject,
        handle explicitHandle: WPHandle? = nil,
        columnIDs: [String] = [],
        iconPNG: Data? = nil
    ) async throws {
        guard let row = try await storedSnapshot(
            for: object,
            handle: explicitHandle ?? object.handle,
            columnIDs: columnIDs,
            iconPNG: iconPNG)
        else { return }
        try await store.upsertObjectSnapshot(row)
    }

    private func storedSnapshot(
        for object: WPObject,
        handle: WPHandle?,
        columnIDs: [String],
        iconPNG: Data?
    ) async throws -> WPStoredObjectSnapshot? {
        guard let handle else { return nil }
        // Capture reads the same registry `register` writes. Enumeration
        // registers first, but shadow resolution captures without registering
        // anything, and on a cold launch that path would otherwise see an
        // empty registry and store no details at all (`32 §7`).
        await loadPersistedColumnsIfNeeded()
        let previous = try await snapshot(for: handle)
        var details = previous?.details ?? [:]
        if !columnIDs.isEmpty {
            let knownIDs = Set(
                knownColumnsByProvider[object.providerID, default: []].map(\.id))
            let additions = columnIDs.filter { !knownIDs.contains($0) }.map {
                WPSnapshotColumn(DetailsColumnDescriptor(
                    id: $0, title: $0, kind: .text,
                    defaultWidth: 120, visibleByDefault: false))
            }
            knownColumnsByProvider[object.providerID, default: []]
                .append(contentsOf: additions)
        }
        let columns = knownColumnsByProvider[object.providerID]
            ?? previous?.columns
            ?? []
        let effectiveColumnIDs = columns.map(\.id)
        if !effectiveColumnIDs.isEmpty {
            details = Dictionary(uniqueKeysWithValues: effectiveColumnIDs.map {
                ($0, object.detailsValue(for: $0))
            })
        }
        // Evaluated here rather than at the two call sites so no future capture
        // path can forget it, and against the *same* column list the details
        // came from (`41 §6`). An empty derivation keeps whatever the previous
        // capture knew: on a cold launch this provider's columns may not be
        // registered yet, and wiping a good answer with a blank one would make
        // the People panel flicker empty on every relaunch.
        let derivedParticipants = WPParticipantDerivation.participants(
            of: object,
            addressPillColumnIDs: columns.filter { $0.kind == .addressPills }.map(\.id))
        let participants = derivedParticipants.isEmpty
            ? (previous?.participants ?? [])
            : derivedParticipants
        // Straight off the object — no walk, no I/O (`48 §8`). Kept from the
        // previous capture when the object answers nil, for the same reason an
        // empty participant derivation is: a cold or unresolved capture must not
        // wipe a good answer and un-date a timeline that was working.
        let createdAt = object.createdAt ?? previous?.createdAt
        let updatedAt = object.updatedAt ?? previous?.updatedAt
        let encodedDetails = details.isEmpty && columns.isEmpty && participants.isEmpty
            && createdAt == nil && updatedAt == nil
            ? nil
            : try PropertyListEncoder().encode(WPSnapshotDetailsPayload(
                values: details, columns: columns,
                participants: participants.isEmpty ? nil : participants,
                createdAt: createdAt, updatedAt: updatedAt))
        let boundedIcon: Data?
        if let iconPNG, iconPNG.count <= Self.maximumIconBytes {
            boundedIcon = iconPNG
        } else {
            boundedIcon = previous?.iconPNG
        }
        return WPStoredObjectSnapshot(
            handle: handle,
            className: object.className,
            providerID: object.providerID,
            title: object.title,
            details: encodedDetails,
            iconPNG: boundedIcon,
            capturedAt: Date())
    }

    public func capture(
        _ objects: [WPObject],
        columnIDs: [String]
    ) async throws {
        var rows: [WPStoredObjectSnapshot] = []
        rows.reserveCapacity(objects.count)
        for object in objects {
            if let row = try await storedSnapshot(
                for: object,
                handle: object.handle,
                columnIDs: columnIDs,
                iconPNG: nil)
            {
                rows.append(row)
            }
        }
        try await store.upsertObjectSnapshots(rows)
    }

    public func register(
        _ columns: [DetailsColumnDescriptor],
        for providerID: String
    ) async {
        guard !columns.isEmpty else { return }
        await loadPersistedColumnsIfNeeded()
        let previous = knownColumnsByProvider[providerID] ?? []
        var byID = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        for column in columns {
            byID[column.id] = WPSnapshotColumn(column)
        }
        // Declared order first, then the previously-known columns this
        // container did not declare, in *their* original order. The ordering
        // has to be deterministic now that it decides whether to write:
        // draining the dictionary's remaining values would vary run to run and
        // rewrite the row on every enumeration.
        let declaredIDs = Set(columns.map(\.id))
        let merged = columns.compactMap { byID[$0.id] }
            + previous.filter { !declaredIDs.contains($0.id) }.compactMap { byID[$0.id] }
        knownColumnsByProvider[providerID] = merged
        guard merged != previous else { return }
        await persistColumns(for: providerID)
    }

    /// Captures the one permitted icon size. Oversized encodings are discarded
    /// while the rest of the fresh snapshot is still persisted.
    public func captureResolvedTarget(
        _ object: WPObject,
        handle: WPHandle,
        columnIDs: [String] = []
    ) async throws {
        let image = await object.icon(size: Self.capturedIconSize)
        let png = Self.pngData(from: image)
        try await capture(
            object,
            handle: handle,
            columnIDs: columnIDs,
            iconPNG: (png?.count ?? 0) <= Self.maximumIconBytes ? png : nil)
    }

    public func delete(_ handle: WPHandle) async throws {
        try await store.deleteObjectSnapshot(for: handle)
    }

    private static func pngData(from image: NSImage?) -> Data? {
        guard let image,
              let tiff = image.tiffRepresentation,
              let representation = NSBitmapImageRep(data: tiff)
        else { return nil }
        return representation.representation(using: .png, properties: [:])
    }
}
