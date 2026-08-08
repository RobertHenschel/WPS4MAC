import AppKit
import Foundation
import WPSKit

let fileSystemProviderID = "org.wps.provider.filesystem"

enum FileSystemClassName {
    static let folder = "org.wps.fs.folder"
    static let templatesFolder = "org.wps.fs.templates-folder"
    static let drivesFolder = "org.wps.fs.drives-folder"
    static let tagsFolder = "org.wps.fs.tags-folder"
    static let volume = "org.wps.fs.volume"
    static let file = "org.wps.fs.file"
    static let app = "org.wps.fs.app"
    static let desktop = "org.wps.fs.desktop"
}

private func withTemplateStyle(
    _ capabilities: ObjectCapabilities, isTemplate: Bool
) -> ObjectCapabilities {
    guard isTemplate else { return capabilities }
    var styled = capabilities
    styled.remove(.rename)
    styled.remove(.delete)
    styled.remove(.trash)
    styled.insert(.template)
    return styled
}

private func systemIcon(forPath path: String, size: CGFloat) -> NSImage {
    let icon = NSWorkspace.shared.icon(forFile: path)
    icon.size = NSSize(width: size, height: size)
    return icon
}

/// The `URLResourceValues` this provider reads once per enumerated item.
///
/// `created`/`modified` do double duty since `48 §4.1`: they still answer the
/// `fs.created`/`fs.modified` columns, and every class below also passes them to
/// `WPObject`'s universal `createdAt`/`updatedAt` — so the whole filesystem
/// branch (files, folders, volumes, People `.person` files, URL `.webloc`
/// bookmarks) is populated for free. A volume that reports no birthtime (FAT,
/// some SMB) yields a nil Created and a real Updated; nothing is invented.
struct FileSystemItemMetadata: Sendable {
    var sizeBytes: Int64?
    var modified: Date?
    var created: Date?
    var typeDescription: String?
    var permissions: String?

    init(
        sizeBytes: Int64? = nil,
        modified: Date? = nil,
        created: Date? = nil,
        typeDescription: String? = nil,
        permissions: String? = nil
    ) {
        self.sizeBytes = sizeBytes
        self.modified = modified
        self.created = created
        self.typeDescription = typeDescription
        self.permissions = permissions
    }

    func detailsValue(for columnID: String) -> DetailsValue {
        switch columnID {
        case FileSystemColumns.size:
            return sizeBytes.map { .byteSize($0) } ?? .none
        case FileSystemColumns.modified:
            return modified.map { .date($0) } ?? .none
        case FileSystemColumns.created:
            return created.map { .date($0) } ?? .none
        case FileSystemColumns.type:
            return typeDescription.map { .text($0) } ?? .none
        case FileSystemColumns.permissions:
            return permissions.map { .text($0) } ?? .none
        default:
            return .none
        }
    }
}

struct FileSystemVolumeMetadata: Sendable, Hashable {
    var localizedName: String?
    var uuid: String?
    var isBrowsable: Bool?
    var isRootFileSystem: Bool?
    var isInternal: Bool?
    var isLocal: Bool?
    var isRemovable: Bool?
    var isEjectable: Bool?
    var isReadOnly: Bool?
    var typeName: String?
    var subtype: Int?
    var mountFromLocation: String?
    var totalCapacity: Int64?
    var availableCapacity: Int64?

    init(
        localizedName: String? = nil,
        uuid: String? = nil,
        isBrowsable: Bool? = nil,
        isRootFileSystem: Bool? = nil,
        isInternal: Bool? = nil,
        isLocal: Bool? = nil,
        isRemovable: Bool? = nil,
        isEjectable: Bool? = nil,
        isReadOnly: Bool? = nil,
        typeName: String? = nil,
        subtype: Int? = nil,
        mountFromLocation: String? = nil,
        totalCapacity: Int64? = nil,
        availableCapacity: Int64? = nil
    ) {
        self.localizedName = localizedName
        self.uuid = uuid
        self.isBrowsable = isBrowsable
        self.isRootFileSystem = isRootFileSystem
        self.isInternal = isInternal
        self.isLocal = isLocal
        self.isRemovable = isRemovable
        self.isEjectable = isEjectable
        self.isReadOnly = isReadOnly
        self.typeName = typeName
        self.subtype = subtype
        self.mountFromLocation = mountFromLocation
        self.totalCapacity = totalCapacity
        self.availableCapacity = availableCapacity
    }

    var canEject: Bool {
        isRootFileSystem != true && (isEjectable == true || isRemovable == true)
    }
}

enum FileSystemColumns {
    static let size = "fs.size"
    static let modified = "fs.modified"
    static let created = "fs.created"
    static let type = "fs.type"
    static let permissions = "fs.permissions"

    static let all: [DetailsColumnDescriptor] = [
        DetailsColumnDescriptor(
            id: size, title: "Size", kind: .byteSize,
            defaultWidth: 80, visibleByDefault: true),
        DetailsColumnDescriptor(
            id: modified, title: "Date Modified", kind: .date,
            defaultWidth: 150, visibleByDefault: true),
        DetailsColumnDescriptor(
            id: type, title: "Type", kind: .text,
            defaultWidth: 160, visibleByDefault: true),
        DetailsColumnDescriptor(
            id: created, title: "Date Created", kind: .date,
            defaultWidth: 150, visibleByDefault: false),
        DetailsColumnDescriptor(
            id: permissions, title: "Permissions", kind: .text,
            defaultWidth: 100, visibleByDefault: false),
    ]
}

public final class FSFolder: WPFolder, @unchecked Sendable {
    let metadata: FileSystemItemMetadata

    init(
        url: URL,
        title: String,
        metadata: FileSystemItemMetadata = .init(),
        isTemplate: Bool = false,
        handle: WPHandle? = nil
    ) {
        self.metadata = metadata
        super.init(
            fileURL: url,
            className: FileSystemClassName.folder,
            providerID: fileSystemProviderID,
            title: title,
            capabilities: withTemplateStyle(
                [.open, .container, .shadowable, .refresh, .properties, .rename],
                isTemplate: isTemplate),
            handle: handle,
            createdAt: metadata.created,
            updatedAt: metadata.modified)
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        let value = metadata.detailsValue(for: columnID)
        return value.isNone ? super.detailsValue(for: columnID) : value
    }

    public override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }

    public override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        if let data = try? ExtendedAttributeStore.data(
            forExtendedAttribute: ExtendedAttributeStore.iconKey, at: fileURL),
           let custom = await WPSStockIcon.image(data: data, size: size)
        {
            return custom
        }
        guard let custom = await WPSStockIcon.folder(size: size, isOpen: isOpen) else {
            return systemIcon(forPath: fileURL.path, size: size)
        }
        return custom
    }
}

/// The real filesystem-backed `<WP_TEMPLATES>` system folder. It deliberately
/// omits rename/delete capabilities; template object management is outside 08.
public final class FSTemplatesFolder: WPFolder, @unchecked Sendable {
    let metadata: FileSystemItemMetadata

    init(
        url: URL,
        title: String,
        metadata: FileSystemItemMetadata = .init(),
        handle: WPHandle? = nil
    ) {
        self.metadata = metadata
        super.init(
            fileURL: url,
            className: FileSystemClassName.templatesFolder,
            providerID: fileSystemProviderID,
            title: title,
            capabilities: [.open, .container, .refresh, .properties],
            handle: handle,
            createdAt: metadata.created,
            updatedAt: metadata.modified)
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        let value = metadata.detailsValue(for: columnID)
        return value.isNone ? super.detailsValue(for: columnID) : value
    }

    public override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }

    public override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        guard let templatesFolderIcon = await WPSStockIcon.image(
            named: "Template_Stack", size: size)
        else {
            return systemIcon(forPath: fileURL.path, size: size)
        }
        return templatesFolderIcon
    }
}

/// The protected, real filesystem-backed `<WP_DRIVES>` system folder.
public final class FSDrivesFolder: WPDrives, @unchecked Sendable {
    let metadata: FileSystemItemMetadata

    init(
        url: URL,
        title: String,
        metadata: FileSystemItemMetadata = .init(),
        handle: WPHandle? = nil
    ) {
        self.metadata = metadata
        super.init(
            fileURL: url,
            className: FileSystemClassName.drivesFolder,
            providerID: fileSystemProviderID,
            title: title,
            capabilities: [.open, .container, .shadowable, .refresh, .properties],
            handle: handle,
            createdAt: metadata.created,
            updatedAt: metadata.modified)
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        let value = metadata.detailsValue(for: columnID)
        return value.isNone ? super.detailsValue(for: columnID) : value
    }

    public override func icon(size: CGFloat) async -> NSImage? {
        await icon(size: size, isOpen: false)
    }

    public override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        return await WPSStockIcon.drives(size: size, isOpen: isOpen)
            ?? systemIcon(forPath: fileURL.path, size: size)
    }
}

/// The protected, real filesystem-backed `<WP_TAGS>` system folder.
public final class FSTagsFolder: WPFolder, @unchecked Sendable {
    let metadata: FileSystemItemMetadata

    init(url: URL, title: String, metadata: FileSystemItemMetadata = .init(), handle: WPHandle? = nil) {
        self.metadata = metadata
        super.init(
            fileURL: url, className: FileSystemClassName.tagsFolder,
            providerID: fileSystemProviderID, title: title,
            capabilities: [.open, .container, .shadowable, .refresh, .properties], handle: handle,
            createdAt: metadata.created, updatedAt: metadata.modified)
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        let value = metadata.detailsValue(for: columnID)
        return value.isNone ? super.detailsValue(for: columnID) : value
    }

    public override func icon(size: CGFloat) async -> NSImage? { await icon(size: size, isOpen: false) }

    public override func icon(size: CGFloat, isOpen: Bool) async -> NSImage? {
        await WPSStockIcon.tags(size: size, isOpen: isOpen) ?? systemIcon(forPath: fileURL.path, size: size)
    }
}

public final class FSVolume: WPRootFolder, @unchecked Sendable {
    let metadata: FileSystemItemMetadata
    let volumeMetadata: FileSystemVolumeMetadata

    init(
        url: URL,
        title: String,
        metadata: FileSystemItemMetadata = .init(),
        volumeMetadata: FileSystemVolumeMetadata = .init(),
        isTemplate: Bool = false,
        handle: WPHandle? = nil
    ) {
        self.metadata = metadata
        self.volumeMetadata = volumeMetadata
        super.init(
            fileURL: url,
            className: FileSystemClassName.volume,
            providerID: fileSystemProviderID,
            title: title,
            capabilities: withTemplateStyle(
                [.open, .container, .shadowable, .refresh, .properties],
                isTemplate: isTemplate),
            handle: handle,
            createdAt: metadata.created,
            updatedAt: metadata.modified)
    }

    public override func icon(size: CGFloat) async -> NSImage? {
        systemIcon(forPath: fileURL.path, size: size)
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        let value = metadata.detailsValue(for: columnID)
        return value.isNone ? super.detailsValue(for: columnID) : value
    }
}

public final class FSFile: WPDataFile, @unchecked Sendable {
    let metadata: FileSystemItemMetadata

    init(
        url: URL,
        title: String,
        metadata: FileSystemItemMetadata = .init(),
        isTemplate: Bool = false,
        handle: WPHandle? = nil
    ) {
        self.metadata = metadata
        super.init(
            fileURL: url,
            className: FileSystemClassName.file,
            providerID: fileSystemProviderID,
            title: title,
            capabilities: withTemplateStyle(
                [.open, .shadowable, .revealInFinder, .properties, .rename],
                isTemplate: isTemplate),
            handle: handle,
            createdAt: metadata.created,
            updatedAt: metadata.modified)
    }

    public override func icon(size: CGFloat) async -> NSImage? {
        systemIcon(forPath: fileURL.path, size: size)
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        let value = metadata.detailsValue(for: columnID)
        return value.isNone ? super.detailsValue(for: columnID) : value
    }
}

public final class FSApp: WPProgramFile, @unchecked Sendable {
    let metadata: FileSystemItemMetadata

    init(
        url: URL,
        title: String,
        metadata: FileSystemItemMetadata = .init(),
        isTemplate: Bool = false,
        handle: WPHandle? = nil
    ) {
        self.metadata = metadata
        super.init(
            fileURL: url,
            className: FileSystemClassName.app,
            providerID: fileSystemProviderID,
            title: title,
            capabilities: withTemplateStyle(
                [.open, .shadowable, .revealInFinder, .properties],
                isTemplate: isTemplate),
            handle: handle,
            createdAt: metadata.created,
            updatedAt: metadata.modified)
    }

    public override func icon(size: CGFloat) async -> NSImage? {
        systemIcon(forPath: fileURL.path, size: size)
    }

    public override func detailsValue(for columnID: String) -> DetailsValue {
        let value = metadata.detailsValue(for: columnID)
        return value.isNone ? super.detailsValue(for: columnID) : value
    }
}
