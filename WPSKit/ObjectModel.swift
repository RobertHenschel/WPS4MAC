import AppKit
import Foundation

/// The open root of the WPS object hierarchy. Instances are immutable snapshots;
/// providers perform mutations and return replacement snapshots.
open class WPObject: Hashable, @unchecked Sendable {
    public let uri: ObjectURI
    /// The registered WPS class name (the SOM class; drives `.CLASSINFO`). A plain
    /// stored property: `WPObject` is a plain open root class, **not** `NSObject`,
    /// so there is no collision with `NSObjectProtocol.className` (ADR-0007).
    public let className: String
    public let providerID: String
    public let title: String
    public let capabilities: ObjectCapabilities
    public let handle: WPHandle?

    /// When this object came into existence, or **nil** when genuinely unknown
    /// (`48-universal-created-updated.md §3`).
    ///
    /// Hoisted to the root class the way OS/2's `WPFileSystem` contributed a
    /// creation date to `wpQueryDetailsData` for every file object, so a
    /// heterogeneous listing — a Search Folder mixing messages and issues, a tag
    /// group, the desktop — has one date every row answers.
    ///
    /// Three rules, and they are the whole contract:
    ///
    /// 1. **Never fabricate.** nil means "genuinely unknown": it renders "—",
    ///    sorts last, and never satisfies a dated universal criterion — "things
    ///    from May" does not include things of unknown date. A Galerie *year*
    ///    folder does not become January 1st; a filesystem with no birthtime has
    ///    no Created.
    /// 2. **A snapshot value**, captured at construction like everything else on
    ///    the object — producing it must never block on I/O, the same contract
    ///    `detailsValue(for:)` and `participants()` carry.
    /// 3. **Strive to populate.** Every class should pass the best value the
    ///    snapshot it is built from already holds (`48 §5` is the census).
    public let createdAt: Date?

    /// The distinct modification moment a class passed at init, if it has one.
    /// Private so the coalescing rule below is the only way to read it: an
    /// immutable class must pass **nothing** here rather than pass `createdAt`
    /// again, or the stored value double-encodes the fallback.
    private let explicitUpdatedAt: Date?

    /// When this object's own state last changed. Falls back to `createdAt`: an
    /// immutable object (a received email, a Slack message) last changed when it
    /// came into existence, so an Updated-sorted mixed listing stays complete
    /// instead of sorting every immutable object to the bottom.
    ///
    /// The fallback lives **only** here. `createdAt` never falls back sideways
    /// to a modification date, so a Created column stays honest about what it
    /// does not know.
    public var updatedAt: Date? { explicitUpdatedAt ?? createdAt }

    public init(
        uri: ObjectURI,
        className: String,
        providerID: String,
        title: String,
        capabilities: ObjectCapabilities,
        handle: WPHandle? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.uri = uri
        self.className = className
        self.providerID = providerID
        self.title = title
        self.capabilities = capabilities
        self.handle = handle
        self.createdAt = createdAt
        self.explicitUpdatedAt = updatedAt
    }

    open func icon(size: CGFloat) async -> NSImage? { nil }

    open func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await icon(size: size)
    }

    open func detailsValue(for columnID: String) -> DetailsValue {
        // "wps.type" (the deprecated `DetailsColumnDescriptor.typeColumnID`,
        // 15-details-view.md §4.2) is matched by literal so this fallback
        // keeps working for any provider still declaring it, without this
        // base class referencing the deprecated symbol itself.
        columnID == "wps.type" ? .text(className) : .none
    }

    open func addressPills(for columnID: String) -> [AddressPillInput]? { nil }

    /// Everyone involved in this object — the mail's From/To/Cc, the message's
    /// author (`41-tag-timeline-view.md §6`). **nil** (the default) means "the
    /// shell derives them from my `.addressPills` columns", which is the right
    /// answer for every class whose people already ride in address columns;
    /// only a class whose participants are *not* addresses (a Slack author is a
    /// bare display name) needs to override.
    ///
    /// **Must never block on I/O** — the same contract `detailsValue(for:)`
    /// carries, and for the same reason: both snapshot capture points call this
    /// on every listing.
    open func participants() -> [WPParticipant]? { nil }

    /// Identity is `uri` equality (`02 §8`): two objects with the same URI are the
    /// same WPS object regardless of subclass. Instances are immutable, so the hash
    /// is stable. The active-object table's singleton guarantee also means awake
    /// objects can be compared by `===`. (Replaces the former `NSObject`
    /// `isEqual`/`hash` overrides; ADR-0007.)
    public static func == (lhs: WPObject, rhs: WPObject) -> Bool { lhs.uri == rhs.uri }
    public func hash(into hasher: inout Hasher) { hasher.combine(uri) }
}

/// Someone involved in an object: an email participant, a message author, a
/// meeting organizer (`41-tag-timeline-view.md §6`).
///
/// `address` is an email when the provider knows one; a participant carried
/// only by display name (a Slack author) leaves it nil. Both fields are
/// optional because a source may know either without the other; a participant
/// with neither is meaningless and is dropped by the derivation below.
public struct WPParticipant: Codable, Hashable, Sendable {
    public let name: String?
    public let address: String?

    public init(name: String?, address: String?) {
        self.name = name
        self.address = address
    }

    /// True when this participant says nothing at all — the one value the
    /// derivation and the snapshot never store.
    public var isEmpty: Bool {
        (name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (address?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// The address to resolve this participant by, or nil if it carries none.
    public var resolvableAddress: String? {
        let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The declared identity to resolve this participant by — **only** when
    /// there is no address at all (`42 §4`).
    ///
    /// The precedence is the safety property of the whole identities feature and
    /// it lives here, in one property, rather than in each consumer's `if`: an
    /// alias can never override, contradict, or quietly win over what an address
    /// says. A participant that has an address is resolved by that address or
    /// not at all.
    public var resolvableIdentity: String? {
        guard resolvableAddress == nil else { return nil }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The two rules of `41 §6`, in one place so snapshot capture and any live
/// reader can never disagree: a class that **declares** its participants wins,
/// and everything else unions the addresses of its `.addressPills` columns.
///
/// Pure and synchronous — it only calls the two I/O-free object hooks.
public enum WPParticipantDerivation {
    public static func participants(
        of object: WPObject, addressPillColumnIDs: [String]
    ) -> [WPParticipant] {
        if let declared = object.participants() {
            return deduplicated(declared)
        }
        var collected: [WPParticipant] = []
        for columnID in addressPillColumnIDs {
            for input in object.addressPills(for: columnID) ?? [] {
                collected.append(WPParticipant(name: input.name, address: input.address))
            }
        }
        return deduplicated(collected)
    }

    /// Order-preserving, keyed the same way the timeline's chips are: an
    /// address (case-folded) identifies a participant, a name-only participant
    /// by its folded name. From/To/Cc overlap constantly, so this is not an
    /// edge case.
    public static func deduplicated(_ participants: [WPParticipant]) -> [WPParticipant] {
        var seen = Set<String>()
        var result: [WPParticipant] = []
        for participant in participants where !participant.isEmpty {
            let address = participant.address?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let key = address.isEmpty
                ? "name:" + (participant.name ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                : "addr:" + address
            guard seen.insert(key).inserted else { continue }
            result.append(participant)
        }
        return result
    }
}

/// An object aggregated into a Documents view.
public protocol WPDocument {
    var documentDeduplicationKey: String { get }
    var documentDate: Date? { get }
}

/// Orthogonal container capability shared by all three storage branches.
public protocol WPContainer: AnyObject where Self: WPObject {
    var defaultViewMode: ContainerViewMode { get }
}

/// Additive spatial relationship used by Open Parent. It describes the parent
/// object; it is deliberately not browser history or an in-place navigation API.
public protocol WPParentLocating: AnyObject where Self: WPObject {
    var parentURI: ObjectURI? { get }
}

/// A synthesized container that partitions another container's children and
/// shares its durable child-position map (`30-tag-grouping.md §6`).
///
/// Only the reading and writing of **child icon positions** is redirected to
/// `childPositionOwner`; view mode, window frame, sort, and every other
/// `FolderEA` field remain the proxy's own. A tag's by-type group is the first
/// consumer: its members are the tag's own abstract children, so their
/// placement belongs to the tag and must survive both the group window and a
/// grouped→flat toggle. Each child appears in exactly one proxy, so the
/// proxies partition the owner's map without key collisions.
public protocol WPChildPositionProxy: AnyObject where Self: WPObject {
    var childPositionOwner: WPObject? { get }
}

/// A synthesized container whose children are all shadows of one and the same
/// provider class (`34-mail-view-in-tag-groups.md §3`).
///
/// The shell's pane routing consults this so the **member class's** provider
/// can offer container views for a window whose container belongs to somebody
/// else — a tag's "Messages (N)" group can be opened with the IMAP Mail View
/// even though the group object itself is shell-owned. Providers may also read
/// it to recognize such a foreign container in `containerPanes(for:)`.
///
/// Like `WPChildPositionProxy` this is a **new** protocol conformed to only by
/// a shell class: no existing protocol gains a requirement and no existing type
/// changes layout, so already-built `.wpsprovider` bundles stay
/// binary-compatible and `apiVersion` is unaffected (ADR-0062 lockstep not
/// triggered).
public protocol WPHomogeneousMemberContainer: AnyObject where Self: WPObject {
    /// The class every member shadows; nil when unknown (the Unresolved group).
    var memberClassName: String? { get }
}

/// A shell-synthesized container whose children are other providers' **live**
/// objects rather than its own — a Search Folder and its result groups
/// (`37 §16.5`).
///
/// A provider is asked for `detailsColumns(for:)` on such a container only when
/// one of its own classes actually appears among the children, so seeing this
/// marker means "declare the columns your objects would have here". Without it a
/// provider guards on its native container type and contributes nothing, which is
/// why a search window showed only the four universal columns.
///
/// Deliberately *not* used for tag windows: those list `WPShadow`s, whose column
/// universe is the offline-safe persisted snapshot descriptors (`32 §4.1`), and
/// widening that is a separate decision.
public protocol WPLiveResultContainer: AnyObject where Self: WPObject {}

open class WPFileSystem: WPObject, @unchecked Sendable {
    public let fileURL: URL

    public init(
        fileURL: URL,
        className: String,
        providerID: String,
        title: String,
        capabilities: ObjectCapabilities,
        handle: WPHandle? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.fileURL = fileURL.standardizedFileURL
        super.init(
            uri: ObjectURI(fileURL: self.fileURL),
            className: className,
            providerID: providerID,
            title: title,
            capabilities: capabilities,
            handle: handle,
            createdAt: createdAt,
            updatedAt: updatedAt)
    }
}

open class WPDataFile: WPFileSystem, @unchecked Sendable {}
open class WPProgramFile: WPDataFile, @unchecked Sendable {}

open class WPFolder: WPFileSystem, WPContainer, WPParentLocating, @unchecked Sendable {
    open var defaultViewMode: ContainerViewMode { .icon }

    open var parentURI: ObjectURI? {
        let parent = fileURL.deletingLastPathComponent().standardizedFileURL
        guard parent.path != fileURL.standardizedFileURL.path else { return nil }
        return ObjectURI(fileURL: parent)
    }
}

open class WPRootFolder: WPFolder, @unchecked Sendable {
    open override var parentURI: ObjectURI? { nil }
}

open class WPDesktop: WPFolder, @unchecked Sendable {
    open override var parentURI: ObjectURI? { nil }
}

/// Faithful system-folder specialization. Concrete storage remains provider-
/// owned and filesystem-backed; this base class only expresses the WPS role.
open class WPDrives: WPFolder, @unchecked Sendable {}

open class WPAbstract: WPObject, @unchecked Sendable {
    public let recordID: String
    public let abstractStyle: WPObjectStyle
    public let containerPresentation: FolderEA?

    public init(
        recordID: String,
        uri: ObjectURI,
        className: String,
        providerID: String,
        title: String,
        capabilities: ObjectCapabilities,
        handle: WPHandle? = nil,
        abstractStyle: WPObjectStyle = [],
        containerPresentation: FolderEA? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.recordID = recordID
        self.abstractStyle = abstractStyle
        self.containerPresentation = containerPresentation
        super.init(
            uri: uri,
            className: className,
            providerID: providerID,
            title: title,
            capabilities: capabilities,
            handle: handle,
            createdAt: createdAt,
            updatedAt: updatedAt)
    }
}

public enum WPShadowTargetState: Sendable {
    case resolved(WPObject)
    case pending(snapshot: WPSnapshot?)
    case unverified(snapshot: WPSnapshot?)
    case stale

    public var target: WPObject? {
        guard case .resolved(let target) = self else { return nil }
        return target
    }

    public var snapshot: WPSnapshot? {
        switch self {
        case .pending(let snapshot), .unverified(let snapshot): return snapshot
        case .resolved, .stale: return nil
        }
    }
}

open class WPShadow: WPAbstract, @unchecked Sendable {
    public let targetHandle: WPHandle
    public let titleMode: WPShadowTitleMode
    public let targetState: WPShadowTargetState

    public var target: WPObject? { targetState.target }
    /// Stale is deliberately narrow: the system of record was reached and the
    /// target is definitively gone. Pending and unreachable targets are healthy
    /// display snapshots, not stale shadows.
    public var isStale: Bool {
        if case .stale = targetState { return true }
        return false
    }
    public var isUnverified: Bool {
        if case .unverified = targetState { return true }
        return false
    }
    public var targetProviderID: String? {
        target?.providerID ?? targetState.snapshot?.providerID
    }

    public init(
        recordID: String,
        uri: ObjectURI,
        providerID: String = "org.wps.shell",
        title: String,
        capabilities: ObjectCapabilities = [.open, .properties, .rename, .delete],
        handle: WPHandle? = nil,
        targetHandle: WPHandle,
        titleMode: WPShadowTitleMode = .followsTarget,
        target: WPObject? = nil,
        targetState: WPShadowTargetState? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.targetHandle = targetHandle
        self.titleMode = titleMode
        self.targetState = targetState
            ?? target.map(WPShadowTargetState.resolved)
            ?? .stale
        // A shadow carries **its own** record's dates — when the shadow was
        // made — not the target's (`48 §13`). Unlike `detailsValue`/`icon`/
        // `participants` below, these are not forwarded: the shadow is a real
        // abstract object, and "when did this reference come into existence" is
        // a different, equally true answer from the target's own dates.
        super.init(
            recordID: recordID,
            uri: uri,
            className: "WPShadow",
            providerID: providerID,
            title: title,
            capabilities: capabilities,
            handle: handle,
            abstractStyle: capabilities.contains(.template) ? [.template] : [],
            createdAt: createdAt,
            updatedAt: updatedAt)
    }

    public override func icon(size: CGFloat) async -> NSImage? {
        if let target { return await target.icon(size: size) }
        return targetState.snapshot?.icon
    }

    public override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        if let target { return await target.icon(size: size, isOpen: isOpen) }
        return targetState.snapshot?.icon
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        target?.detailsValue(for: columnID)
            ?? targetState.snapshot?.details[columnID]
            ?? super.detailsValue(for: columnID)
    }

    public override func addressPills(for columnID: String) -> [AddressPillInput]? {
        target?.addressPills(for: columnID)
    }

    /// Forwards to the target for exactly the reason `addressPills` does: the
    /// participants belong to the object the shadow stands for, not to
    /// `WPShadow`. A cold shadow answers `nil`, which is why the snapshot
    /// carries a captured copy (`41 §6`).
    public override func participants() -> [WPParticipant]? {
        target?.participants()
    }
}

open class WPAbstractFolder: WPAbstract, WPContainer, @unchecked Sendable {
    open var defaultViewMode: ContainerViewMode { .icon }
}

open class WPTransient: WPObject, @unchecked Sendable {}

open class WPTransientFolder: WPTransient, WPContainer, @unchecked Sendable {
    open var defaultViewMode: ContainerViewMode { .icon }
}

/// Shell-owned recovery snapshot for an abstract record whose registered class
/// is currently unavailable. Persistent state remains untouched.
open class WPUnavailableAbstract: WPAbstract, @unchecked Sendable {
    public let unavailableClassName: String

    public init(
        recordID: String,
        uri: ObjectURI,
        unavailableClassName: String,
        title: String,
        handle: WPHandle?,
        style: WPObjectStyle,
        containerPresentation: FolderEA?,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.unavailableClassName = unavailableClassName
        var capabilities: ObjectCapabilities = [.properties]
        if style.contains(.template) { capabilities.insert(.template) }
        super.init(
            recordID: recordID,
            uri: uri,
            className: unavailableClassName,
            providerID: "org.wps.shell.unavailable",
            title: title,
            capabilities: capabilities,
            handle: handle,
            abstractStyle: style,
            containerPresentation: containerPresentation,
            createdAt: createdAt,
            updatedAt: updatedAt)
    }
}

/// The persisted `properties` payload of a `WPShadow` abstract record. The *write*
/// side (the shadow-creation gesture) lands with the shadow slice; the *read* side
/// exists now so the runtime can awaken a located shadow through the `contents(of:)`
/// union (ADR-0008). Handle and capabilities are stored as raw values to avoid
/// coupling the payload's `Codable` to those types.
public struct WPShadowProperties: Codable, Sendable, Hashable {
    public var title: String
    public var targetHandleRawValue: UInt64
    public var capabilitiesRawValue: Int

    public init(
        title: String,
        targetHandle: WPHandle,
        capabilities: ObjectCapabilities = [.open, .properties, .delete]
    ) {
        self.title = title
        self.targetHandleRawValue = targetHandle.rawValue
        self.capabilitiesRawValue = capabilities.rawValue
    }

    public var targetHandle: WPHandle { WPHandle(rawValue: targetHandleRawValue) }
    public var capabilities: ObjectCapabilities { ObjectCapabilities(rawValue: capabilitiesRawValue) }

    public func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    public init(decoding data: Data) throws {
        self = try PropertyListDecoder().decode(WPShadowProperties.self, from: data)
    }
}

public enum WPShadowTitleMode: String, Codable, Sendable, Hashable {
    case followsTarget
    case fixed
}

/// Minimal class-owned shadow state for all new writes. The common abstract
/// envelope owns the fallback title and style; capabilities are class behavior.
public struct WPShadowPayload: Codable, Sendable, Hashable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var targetHandleRawValue: UInt64
    public var titleMode: WPShadowTitleMode

    public init(
        schemaVersion: Int = WPShadowPayload.currentSchemaVersion,
        targetHandle: WPHandle,
        titleMode: WPShadowTitleMode = .followsTarget
    ) {
        self.schemaVersion = schemaVersion
        self.targetHandleRawValue = targetHandle.rawValue
        self.titleMode = titleMode
    }

    public var targetHandle: WPHandle { WPHandle(rawValue: targetHandleRawValue) }

    public func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    /// Accepts the current payload and both raw/enveloped legacy shadow blobs.
    /// Legacy values are normalized in memory and are not rewritten on read.
    public static func decode(_ data: Data) throws -> Self {
        if let payload = try? PropertyListDecoder().decode(Self.self, from: data) {
            guard payload.schemaVersion > 0,
                  payload.schemaVersion <= currentSchemaVersion
            else {
                throw WPSRuntimeError.unsupportedShadowStateVersion(
                    payload.schemaVersion)
            }
            return payload
        }
        if let legacy = try? WPShadowProperties(decoding: data) {
            return Self(targetHandle: legacy.targetHandle, titleMode: .fixed)
        }
        throw WPSRuntimeError.invalidShadowState
    }
}
