import CoreGraphics
import Darwin
import Foundation

public struct FolderEA: Codable, Sendable {
    /// The persisted per-object default view (`"icon"`/`"details"`/`"pane:<id>"`,
    /// `ContainerViewMode.rawValue`). Nil means "not customized": the object's
    /// class default applies (`15-details-view.md §9`).
    public var viewMode: String?
    public var iconSize: Int
    /// The persisted icon arrangement. **Nil means "never chosen"**: the class
    /// default applies — the container's first provider details column declaring
    /// `DetailsColumnDescriptor.defaultSort`, else manual (`53 §4`). Exactly the
    /// `viewMode` rule above, and the reason an IMAP mailbox opens Date-sorted
    /// without anyone configuring it.
    ///
    /// Values: `"manual"`, `"name"`, `"type"`, or `"column:<detailsColumnID>"`.
    /// An unrecognized value — including a `column:` id whose provider no longer
    /// declares it — resolves to the class default rather than erroring;
    /// `ObjectSortRules.resolve` is total.
    ///
    /// **Persisted under a new key, `sortAttribute`** (ADR-0173). The old field
    /// was non-optional, so the synthesized encoder wrote it on *every* save —
    /// a moved window or notebook frame was enough to bake `"manual"` into an
    /// EA nobody had configured. Under the old key `"manual"` is therefore
    /// ambiguous (a real arrangement, or just the default), and reading it as a
    /// choice is exactly what kept the owner's IMAP mailboxes alphabetical. A
    /// fresh key makes the distinction structural instead of guessed: anything
    /// written from plan 53 on is a real choice and is always honoured, and the
    /// legacy key is consulted only for the two spellings that were never
    /// ambiguous (see `init(from:)`).
    public var sortKey: String?
    public var sortAscending: Bool
    public var windowFrame: EARect?
    /// Last frame of this object's *properties notebook* window, saved when the
    /// user moves or resizes it (`09-properties-notebook.md §12`). Distinct from
    /// `windowFrame`, which belongs to a container's open folder window: an
    /// object can have both, and a non-container object has only this one.
    public var notebookFrame: EARect?
    public var childPositions: [String: EAPoint]
    /// Durable abstract-child positions keyed by decimal WPHandle value.
    public var abstractPositions: [String: EAPoint]
    /// Persisted Details-view layout (`15-details-view.md §6`). Absent means
    /// the defaults: all universal columns, the provider `visibleByDefault`
    /// set, natural divider position, Title-ascending sort.
    public var details: DetailsViewEA?

    public init(
        viewMode: String? = nil,
        iconSize: Int = 48,
        sortKey: String? = nil,
        sortAscending: Bool = true,
        windowFrame: EARect? = nil,
        notebookFrame: EARect? = nil,
        childPositions: [String: EAPoint] = [:],
        abstractPositions: [String: EAPoint] = [:],
        details: DetailsViewEA? = nil
    ) {
        self.viewMode = viewMode
        self.iconSize = iconSize
        self.sortKey = sortKey
        self.sortAscending = sortAscending
        self.windowFrame = windowFrame
        self.notebookFrame = notebookFrame
        self.childPositions = childPositions
        self.abstractPositions = abstractPositions
        self.details = details
    }

    private enum CodingKeys: String, CodingKey {
        case viewMode, iconSize, sortAttribute, sortAscending, windowFrame, notebookFrame,
             childPositions, abstractPositions, details
        /// Pre-plan-53 spelling, read-only. See `sortKey`.
        case legacySortKey = "sortKey"
    }

    /// Written by hand rather than synthesized, because `sortAttribute` does not
    /// match its property name and the legacy key is never written back.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(viewMode, forKey: .viewMode)
        try container.encode(iconSize, forKey: .iconSize)
        try container.encodeIfPresent(sortKey, forKey: .sortAttribute)
        try container.encode(sortAscending, forKey: .sortAscending)
        try container.encodeIfPresent(windowFrame, forKey: .windowFrame)
        try container.encodeIfPresent(notebookFrame, forKey: .notebookFrame)
        try container.encode(childPositions, forKey: .childPositions)
        try container.encode(abstractPositions, forKey: .abstractPositions)
        try container.encodeIfPresent(details, forKey: .details)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        viewMode = try values.decodeIfPresent(String.self, forKey: .viewMode)
        iconSize = try values.decodeIfPresent(Int.self, forKey: .iconSize) ?? 48
        // No `?? "manual"` fallback anywhere here: absence is the point — a
        // container nobody has configured gets its class's declared order.
        if let attribute = try values.decodeIfPresent(String.self, forKey: .sortAttribute) {
            sortKey = attribute
        } else {
            // The legacy key was written on every save, so `"manual"` there
            // carries no information and must not suppress the class default.
            // `"name"` and `"type"` could only ever have come from the Sort
            // page, so those two are real choices and are carried forward.
            let legacy = try values.decodeIfPresent(String.self, forKey: .legacySortKey)
            sortKey = (legacy == "name" || legacy == "type") ? legacy : nil
        }
        sortAscending = try values.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? true
        windowFrame = try values.decodeIfPresent(EARect.self, forKey: .windowFrame)
        notebookFrame = try values.decodeIfPresent(EARect.self, forKey: .notebookFrame)
        childPositions = try values.decodeIfPresent(
            [String: EAPoint].self, forKey: .childPositions) ?? [:]
        abstractPositions = try values.decodeIfPresent(
            [String: EAPoint].self, forKey: .abstractPositions) ?? [:]
        details = try values.decodeIfPresent(DetailsViewEA.self, forKey: .details)
    }
}

/// Persisted Details-view layout (`15-details-view.md §6`), stored per
/// container like the rest of `FolderEA`. `sortCriteria` is the ordered
/// Details-view sort chain; the legacy single-column fields remain decodable
/// so folder EAs written before multi-column sorting continue to work.
public struct DetailsViewEA: Codable, Sendable {
    /// Universal (left) pane column order, nil until slice 4 customizes it.
    public var left: [Column]?
    /// Provider (right) pane column order, nil until slice 4 customizes it.
    public var right: [Column]?
    /// Divider distance from the left edge, in points.
    public var splitX: Double?
    /// Ordered primary, secondary, ... Details-view sort criteria. Nil means
    /// no multi-sort state was written yet; an empty array is an explicit
    /// chain with no visible sort column (rows use deterministic fallback).
    public var sortCriteria: [SortCriterion]?
    /// Legacy single-column persistence, retained for backward compatibility.
    public var sortColumnID: String?
    public var sortAscending: Bool
    /// The user explicitly hid the Tags column in this container, so tag
    /// suggestions must stop auto-revealing it (`32-tag-suggestion-rules.md
    /// §6`). Only an explicit hide sets it and only an explicit show clears
    /// it; the auto-reveal itself is session-only and never persisted, so a
    /// suggestion once seen can never pin the column on.
    public var suppressTagsAutoReveal: Bool?

    public struct SortCriterion: Codable, Sendable, Equatable {
        public var columnID: String
        public var ascending: Bool

        public init(columnID: String, ascending: Bool = true) {
            self.columnID = columnID
            self.ascending = ascending
        }
    }

    public struct Column: Codable, Sendable {
        public var id: String
        public var width: Double

        public init(id: String, width: Double) {
            self.id = id
            self.width = width
        }
    }

    public init(
        left: [Column]? = nil,
        right: [Column]? = nil,
        splitX: Double? = nil,
        sortCriteria: [SortCriterion]? = nil,
        sortColumnID: String? = nil,
        sortAscending: Bool = true,
        suppressTagsAutoReveal: Bool? = nil
    ) {
        self.left = left
        self.right = right
        self.splitX = splitX
        self.sortCriteria = sortCriteria
        self.sortColumnID = sortColumnID
        self.sortAscending = sortAscending
        self.suppressTagsAutoReveal = suppressTagsAutoReveal
    }

    private enum CodingKeys: String, CodingKey {
        case left, right, splitX, sortCriteria, sortColumnID, sortAscending
        case suppressTagsAutoReveal
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        left = try values.decodeIfPresent([Column].self, forKey: .left)
        right = try values.decodeIfPresent([Column].self, forKey: .right)
        splitX = try values.decodeIfPresent(Double.self, forKey: .splitX)
        sortCriteria = try values.decodeIfPresent([SortCriterion].self, forKey: .sortCriteria)
        sortColumnID = try values.decodeIfPresent(String.self, forKey: .sortColumnID)
        sortAscending = try values.decodeIfPresent(Bool.self, forKey: .sortAscending) ?? true
        suppressTagsAutoReveal = try values.decodeIfPresent(
            Bool.self, forKey: .suppressTagsAutoReveal)
    }

    /// New ordered state when present, otherwise the legacy single-column
    /// state promoted to a one-element chain.
    public var resolvedSortCriteria: [SortCriterion]? {
        if let sortCriteria { return sortCriteria }
        guard let sortColumnID else { return nil }
        return [SortCriterion(columnID: sortColumnID, ascending: sortAscending)]
    }

    /// Stores the ordered chain and mirrors its primary criterion into the
    /// legacy fields so an older build can still honor the first sort key.
    public mutating func setSortCriteria(_ criteria: [SortCriterion]) {
        sortCriteria = criteria
        sortColumnID = criteria.first?.columnID
        sortAscending = criteria.first?.ascending ?? true
    }
}

/// The binary-plist payload stored in `org.wps.classinfo`.
///
/// `template` is decoded with a false default so class-info EAs written by the
/// smallest version remain valid after the template style bit is introduced.
public struct ClassInfoEA: Codable, Sendable {
    public var className: String?
    public var handle: UInt64?
    public var settings: [String: Data]?
    public var template: Bool

    public init(
        className: String? = nil,
        handle: UInt64? = nil,
        settings: [String: Data]? = nil,
        template: Bool = false
    ) {
        self.className = className
        self.handle = handle
        self.settings = settings
        self.template = template
    }

    private enum CodingKeys: String, CodingKey {
        case className, handle, settings, template
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        className = try values.decodeIfPresent(String.self, forKey: .className)
        handle = try values.decodeIfPresent(UInt64.self, forKey: .handle)
        settings = try values.decodeIfPresent([String: Data].self, forKey: .settings)
        template = try values.decodeIfPresent(Bool.self, forKey: .template) ?? false
    }
}

public struct EAPoint: Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(_ point: CGPoint) {
        x = point.x
        y = point.y
    }

    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct EARect: Codable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.size.width
        height = rect.size.height
    }

    public var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

/// Shared xattr gateway for the filesystem provider and shell. Class metadata
/// must be visible to the provider during classification, while folder view
/// state is consumed by the shell's container windows.
public enum ExtendedAttributeStore {
    public static let folderKey = "org.wps.folder"
    public static let classInfoKey = "org.wps.classinfo"
    /// Raw PNG/JPEG/TIFF bytes for a filesystem object's custom icon. This is
    /// deliberately separate from class metadata, matching the OS/2 `.ICON`
    /// extended-attribute role.
    public static let iconKey = "org.wps.icon"

    public static func folder(at url: URL) throws -> FolderEA {
        guard let data = try data(for: folderKey, at: url) else { return FolderEA() }
        return try PropertyListDecoder().decode(FolderEA.self, from: data)
    }

    public static func write(_ folder: FolderEA, at url: URL) throws {
        try set(encode(folder), for: folderKey, at: url)
    }

    public static func classInfo(at url: URL) throws -> ClassInfoEA {
        guard let data = try data(for: classInfoKey, at: url) else {
            return ClassInfoEA()
        }
        return try PropertyListDecoder().decode(ClassInfoEA.self, from: data)
    }

    public static func write(_ classInfo: ClassInfoEA, at url: URL) throws {
        try set(encode(classInfo), for: classInfoKey, at: url)
    }

    /// Provider-owned EA payloads use the same errno handling as the two core
    /// WPS EAs without being folded into either core schema.
    public static func data(forExtendedAttribute name: String, at url: URL) throws -> Data? {
        try data(for: name, at: url)
    }

    public static func write(
        _ data: Data, forExtendedAttribute name: String, at url: URL
    ) throws {
        try set(data, for: name, at: url)
    }

    public static func removeExtendedAttribute(_ name: String, at url: URL) throws {
        let result = url.path.withCString { path in
            name.withCString { key in removexattr(path, key, 0) }
        }
        guard result == 0 || errno == ENOATTR else {
            throw posixError("remove", name: name, url: url)
        }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(value)
    }

    private static func data(for name: String, at url: URL) throws -> Data? {
        let size = url.path.withCString { path in
            name.withCString { key in getxattr(path, key, nil, 0, 0, 0) }
        }
        if size < 0 {
            if errno == ENOATTR { return nil }
            throw posixError("read", name: name, url: url)
        }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { bytes in
            url.path.withCString { path in
                name.withCString { key in
                    getxattr(path, key, bytes.baseAddress, size, 0, 0)
                }
            }
        }
        guard read == size else { throw posixError("read", name: name, url: url) }
        return data
    }

    private static func set(_ data: Data, for name: String, at url: URL) throws {
        let result = data.withUnsafeBytes { bytes in
            url.path.withCString { path in
                name.withCString { key in
                    setxattr(path, key, bytes.baseAddress, data.count, 0, 0)
                }
            }
        }
        guard result == 0 else { throw posixError("write", name: name, url: url) }
    }

    private static func posixError(_ operation: String, name: String, url: URL) -> Error {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [NSLocalizedDescriptionKey:
                "Could not \(operation) \(name) on \(url.path): \(String(cString: strerror(errno)))"])
    }
}
