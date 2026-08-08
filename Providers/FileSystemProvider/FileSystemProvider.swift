import AppKit
import Foundation
import WPSKit

public final class FileSystemObjectProvider: ObjectProvider, TemplateProductIconProviding,
    @unchecked Sendable
{
    public let providerID = fileSystemProviderID
    public let uriSchemes = ["file"]
    public let providerDisplayName = "File System"

    private let host: any ProviderHost
    private let watcher = FileSystemFolderWatcher()
    private let volumeObserver = FileSystemVolumeObserver()
    private let mountedVolumeSource: @Sendable () -> [URL]

    init(
        host: any ProviderHost,
        mountedVolumeSource: @escaping @Sendable () -> [URL] = {
            FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: Array(FileSystemObjectProvider.volumeResourceKeys),
                options: [.skipHiddenVolumes]) ?? []
        }
    ) {
        self.host = host
        self.mountedVolumeSource = mountedVolumeSource
    }

    public func providerClasses() -> [WPClassDescriptor] {
        [
            descriptor(
                className: FileSystemClassName.folder,
                parent: "WPFolder",
                capabilities: [.open, .container, .shadowable, .refresh, .properties, .rename],
                displayName: "Folder"),
            descriptor(
                className: FileSystemClassName.templatesFolder,
                parent: "WPFolder",
                capabilities: [.open, .container, .refresh, .properties],
                displayName: "Templates Folder"),
            descriptor(
                className: FileSystemClassName.drivesFolder,
                parent: "WPDrives",
                capabilities: [.open, .container, .shadowable, .refresh, .properties],
                displayName: "Drives Folder"),
            descriptor(
                className: FileSystemClassName.tagsFolder,
                parent: "WPFolder",
                capabilities: [.open, .container, .shadowable, .refresh, .properties],
                displayName: "Tags Folder"),
            descriptor(
                className: FileSystemClassName.volume,
                parent: "WPRootFolder",
                capabilities: [.open, .container, .shadowable, .refresh, .properties],
                displayName: "Disk Drive"),
            descriptor(
                className: FileSystemClassName.file,
                parent: "WPDataFile",
                capabilities: [.open, .shadowable, .revealInFinder, .properties, .rename],
                displayName: "Data File"),
            descriptor(
                className: FileSystemClassName.app,
                parent: "WPProgramFile",
                capabilities: [.open, .shadowable, .revealInFinder, .properties],
                displayName: "Program"),
            descriptor(
                className: FileSystemClassName.desktop,
                parent: "WPDesktop",
                capabilities: [.open, .container, .refresh, .properties],
                displayName: "Desktop"),
        ]
    }

    private func descriptor(
        className: String,
        parent: String,
        capabilities: ObjectCapabilities,
        displayName: String
    ) -> WPClassDescriptor {
        WPClassDescriptor(
            className: className,
            parentClassName: parent,
            providerID: providerID,
            defaultCapabilities: capabilities,
            classDisplayName: displayName,
            awaken: { [self] identity, handle in
                try awaken(identity, as: className, handle: handle)
            })
    }

    public func awaken(_ identity: WPIdentity, handle: WPHandle?) async throws -> WPObject {
        let url = try resolveURL(identity)
        guard let object = classify(url, handle: handle) else {
            throw ProviderError.unresolvable(identity.uri)
        }
        return object
    }

    private func awaken(
        _ identity: WPIdentity,
        as className: String,
        handle: WPHandle?
    ) throws -> WPObject {
        let url = try resolveURL(identity)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProviderError.unresolvable(identity.uri)
        }
        let snapshot = metadata(for: url)
        let title = snapshot.name
        let isTemplate = (try? ExtendedAttributeStore.classInfo(at: snapshot.url).template) ?? false
        switch className {
        case FileSystemClassName.folder:
            return FSFolder(
                url: snapshot.url, title: title, metadata: snapshot.metadata,
                isTemplate: isTemplate, handle: handle)
        case FileSystemClassName.templatesFolder:
            return FSTemplatesFolder(
                url: snapshot.url, title: title, metadata: snapshot.metadata, handle: handle)
        case FileSystemClassName.drivesFolder:
            return FSDrivesFolder(
                url: snapshot.url, title: title, metadata: snapshot.metadata, handle: handle)
        case FileSystemClassName.tagsFolder:
            return FSTagsFolder(
                url: snapshot.url, title: title, metadata: snapshot.metadata, handle: handle)
        case FileSystemClassName.volume:
            return FSVolume(
                url: snapshot.url, title: title, metadata: snapshot.metadata,
                volumeMetadata: snapshot.volumeMetadata,
                isTemplate: isTemplate, handle: handle)
        case FileSystemClassName.file:
            return FSFile(
                url: snapshot.url, title: title, metadata: snapshot.metadata,
                isTemplate: isTemplate, handle: handle)
        case FileSystemClassName.app:
            return FSApp(
                url: snapshot.url, title: title, metadata: snapshot.metadata,
                isTemplate: isTemplate, handle: handle)
        case FileSystemClassName.desktop:
            return WPDesktop(
                fileURL: snapshot.url,
                className: FileSystemClassName.desktop,
                providerID: providerID,
                title: title.isEmpty ? "WPDesktop" : title,
                capabilities: [.open, .container, .refresh, .properties],
                handle: handle,
                // The birthtime/mtime this provider already reads for its
                // `fs.created`/`fs.modified` columns (`48 §4.1`). The desktop is
                // a real folder, so it answers them like any other.
                createdAt: snapshot.metadata.created,
                updatedAt: snapshot.metadata.modified)
        default:
            throw WPSRuntimeError.unknownClass(className)
        }
    }

    public func resolve(_ uri: ObjectURI) async throws -> WPObject {
        guard let url = uri.fileURL else { throw ProviderError.unresolvable(uri) }
        return try await awaken(.fileSystem(bookmark: nil, path: url.path), handle: nil)
    }

    private func resolveURL(_ identity: WPIdentity) throws -> URL {
        guard case .fileSystem(let bookmark, let path) = identity else {
            throw ProviderError.unresolvable(identity.uri)
        }
        if let bookmark {
            var stale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &stale),
                FileManager.default.fileExists(atPath: resolved.path)
            {
                return resolved.standardizedFileURL
            }
        }
        let url = URL(filePath: path).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProviderError.unresolvable(identity.uri)
        }
        return url
    }

    static let resourceKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isPackageKey, .isApplicationKey, .isSymbolicLinkKey,
        .isVolumeKey, .localizedNameKey, .isHiddenKey,
        .fileSizeKey, .contentModificationDateKey, .creationDateKey,
        .localizedTypeDescriptionKey, .fileSecurityKey,
    ]

    static let volumeResourceKeys: Set<URLResourceKey> = resourceKeys.union([
        .volumeLocalizedNameKey, .volumeUUIDStringKey, .volumeIsBrowsableKey,
        .volumeIsRootFileSystemKey, .volumeIsInternalKey, .volumeIsLocalKey,
        .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsReadOnlyKey,
        .volumeTypeNameKey, .volumeSubtypeKey, .volumeMountFromLocationKey,
        .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
    ])

    func classify(_ originalURL: URL, handle: WPHandle? = nil) -> WPObject? {
        let snapshot = metadata(for: originalURL)
        let values = snapshot.values
        let classInfo = try? ExtendedAttributeStore.classInfo(at: snapshot.url)
        let isTemplate = classInfo?.template ?? false
        let effectiveHandle = handle ?? classInfo?.handle.map { WPHandle(rawValue: $0) }
        if values?.isApplication == true {
            return FSApp(
                url: snapshot.url, title: snapshot.name,
                metadata: snapshot.metadata, isTemplate: isTemplate, handle: effectiveHandle)
        }
        if values?.isVolume == true {
            return FSVolume(
                url: snapshot.url, title: snapshot.name,
                metadata: snapshot.metadata, volumeMetadata: snapshot.volumeMetadata,
                isTemplate: isTemplate, handle: effectiveHandle)
        }
        if values?.isDirectory == true && values?.isPackage != true {
            if classInfo?.className == FileSystemClassName.templatesFolder {
                return FSTemplatesFolder(
                    url: snapshot.url, title: snapshot.name,
                    metadata: snapshot.metadata, handle: effectiveHandle)
            }
            if classInfo?.className == FileSystemClassName.drivesFolder {
                return FSDrivesFolder(
                    url: snapshot.url, title: snapshot.name,
                    metadata: snapshot.metadata, handle: effectiveHandle)
            }
            if classInfo?.className == FileSystemClassName.tagsFolder {
                return FSTagsFolder(
                    url: snapshot.url, title: snapshot.name,
                    metadata: snapshot.metadata, handle: effectiveHandle)
            }
            return FSFolder(
                url: snapshot.url, title: snapshot.name,
                metadata: snapshot.metadata, isTemplate: isTemplate, handle: effectiveHandle)
        }
        return FSFile(
            url: snapshot.url, title: snapshot.name,
            metadata: snapshot.metadata, isTemplate: isTemplate, handle: effectiveHandle)
    }

    private struct MetadataSnapshot {
        let url: URL
        let values: URLResourceValues?
        let name: String
        let metadata: FileSystemItemMetadata
        let volumeMetadata: FileSystemVolumeMetadata
    }

    private func metadata(for originalURL: URL) -> MetadataSnapshot {
        var url = originalURL.standardizedFileURL
        var values = try? url.resourceValues(forKeys: Self.volumeResourceKeys)
        if values?.isSymbolicLink == true {
            let resolved = url.resolvingSymlinksInPath()
            if let resolvedValues = try? resolved.resourceValues(forKeys: Self.volumeResourceKeys) {
                url = resolved
                values = resolvedValues
            }
        }
        let metadata = FileSystemItemMetadata(
            sizeBytes: values?.isDirectory == true ? nil : values?.fileSize.map(Int64.init),
            modified: values?.contentModificationDate,
            created: values?.creationDate,
            typeDescription: values?.localizedTypeDescription,
            permissions: permissionsSummary(values))
        let volumeMetadata = FileSystemVolumeMetadata(
            localizedName: values?.volumeLocalizedName,
            uuid: values?.volumeUUIDString,
            isBrowsable: values?.volumeIsBrowsable,
            isRootFileSystem: values?.volumeIsRootFileSystem,
            isInternal: values?.volumeIsInternal,
            isLocal: values?.volumeIsLocal,
            isRemovable: values?.volumeIsRemovable,
            isEjectable: values?.volumeIsEjectable,
            isReadOnly: values?.volumeIsReadOnly,
            typeName: values?.volumeTypeName,
            subtype: values?.volumeSubtype,
            mountFromLocation: values?.volumeMountFromLocation,
            totalCapacity: values?.volumeTotalCapacity.map(Int64.init),
            availableCapacity: values?.volumeAvailableCapacity.map(Int64.init))
        let name: String
        if values?.isVolume == true {
            name = values?.volumeLocalizedName
                ?? values?.localizedName
                ?? (url.path == "/" ? "/" : url.lastPathComponent)
        } else {
            name = values?.localizedName ?? url.lastPathComponent
        }
        return MetadataSnapshot(
            url: url,
            values: values,
            name: name,
            metadata: metadata,
            volumeMetadata: volumeMetadata)
    }

    private func permissionsSummary(_ values: URLResourceValues?) -> String? {
        guard let fileSecurity = values?.fileSecurity else { return nil }
        var mode: mode_t = 0
        guard CFFileSecurityGetMode(
            unsafeBitCast(fileSecurity, to: CFFileSecurity.self), &mode)
        else { return nil }
        let bits = UInt16(mode & 0o777)
        var summary = ""
        for shift in stride(from: 8, through: 0, by: -3) {
            summary += bits & (1 << shift) != 0 ? "r" : "-"
            summary += bits & (1 << (shift - 1)) != 0 ? "w" : "-"
            summary += bits & (1 << (shift - 2)) != 0 ? "x" : "-"
        }
        return summary
    }

    public func children(of container: WPObject & WPContainer) async throws -> [WPObject] {
        guard let fileSystemContainer = container as? WPFileSystem else {
            throw ProviderError.notAContainer(container.uri)
        }
        let contents: [URL]
        do {
            contents = try FileManager.default.contentsOfDirectory(
                at: fileSystemContainer.fileURL,
                includingPropertiesForKeys: Array(Self.resourceKeys),
                options: [.skipsHiddenFiles])
        } catch {
            host.log(
                .error,
                "Enumeration failed for \(fileSystemContainer.fileURL.path): \(error.localizedDescription)")
            throw ProviderError.enumerationFailed(
                container.uri, underlying: error.localizedDescription)
        }
        var objects = contents.compactMap { classify($0) }
        if container is FSDrivesFolder {
            objects.append(contentsOf: mountedVolumes())
        }
        var seen = Set<ObjectURI>()
        return objects.filter { seen.insert($0.uri).inserted }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    public func detailsColumns(
        for container: WPObject & WPContainer
    ) async -> [DetailsColumnDescriptor] {
        container is WPFileSystem ? FileSystemColumns.all : []
    }

    private func mountedVolumes() -> [WPObject] {
        var urls = mountedVolumeSource()
        let root = URL(filePath: "/", directoryHint: .isDirectory).standardizedFileURL
        if !urls.contains(where: { $0.standardizedFileURL == root }),
           (try? root.resourceValues(forKeys: [.isVolumeKey]).isVolume) == true
        {
            urls.append(root)
        }
        var seen = Set<ObjectURI>()
        return urls.compactMap { url -> WPObject? in
            let standardized = url.standardizedFileURL
            let snapshot = metadata(for: standardized)
            guard Self.shouldIncludeMountedVolume(
                isBrowsable: snapshot.volumeMetadata.isBrowsable)
            else { return nil }
            let object = FSVolume(
                url: snapshot.url,
                title: snapshot.name.isEmpty
                    ? (snapshot.url.path == "/" ? "/" : snapshot.url.lastPathComponent)
                    : snapshot.name,
                metadata: snapshot.metadata,
                volumeMetadata: snapshot.volumeMetadata)
            return seen.insert(object.uri).inserted ? object : nil
        }
    }

    static func shouldIncludeMountedVolume(isBrowsable: Bool?) -> Bool {
        isBrowsable != false
    }

    public func providerIcon(size: CGFloat) async -> NSImage? {
        let icon = NSWorkspace.shared.icon(forFile: "/")
        let copy = icon.copy() as! NSImage
        copy.size = NSSize(width: size, height: size)
        return copy
    }

    public func open(_ object: WPObject) async throws -> OpenBehavior {
        if object.capabilities.contains(.container), object is any WPContainer {
            return .container
        }
        guard let fileObject = object as? WPFileSystem else {
            throw ProviderError.unresolvable(object.uri)
        }
        if object is FSApp {
            let configuration = NSWorkspace.OpenConfiguration()
            _ = try await NSWorkspace.shared.openApplication(
                at: fileObject.fileURL, configuration: configuration)
        } else {
            _ = await MainActor.run {
                NSWorkspace.shared.open(fileObject.fileURL)
            }
        }
        return .external
    }

    public func objectCommands(for object: WPObject) async -> [ProviderObjectCommand] {
        guard let volume = object as? FSVolume, volume.volumeMetadata.canEject else { return [] }
        return [ProviderObjectCommand(
            id: "org.wps.fs.eject", title: "Eject", isOpenVariant: false)]
    }

    public func performCommand(id: String, on object: WPObject) async throws {
        guard id == "org.wps.fs.eject",
              let volume = object as? FSVolume,
              volume.volumeMetadata.canEject
        else { throw ProviderError.unsupportedOperation("command") }
        do {
            _ = try await MainActor.run {
                try NSWorkspace.shared.unmountAndEjectDevice(at: volume.fileURL)
            }
        } catch {
            throw ProviderError.operationFailed(
                "Could not eject \(volume.title): \(error.localizedDescription)")
        }
    }

    public func createObject(_ request: WPObjectCreationRequest) async throws
        -> WPObjectCreationResult
    {
        guard request.className == FileSystemClassName.folder,
            let folder = request.destination as? WPFileSystem
        else {
            throw ProviderError.unsupportedOperation("create instance")
        }

        let requestedName = request.proposedName?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let baseName = requestedName.flatMap { $0.isEmpty ? nil : $0 } ?? "New Folder"
        guard !baseName.contains("/") else {
            throw ProviderError.operationFailed("\"\(baseName)\" is not a valid name.")
        }

        let url = uniqueChildURL(in: folder.fileURL, baseName: baseName)
        do {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false)
        } catch {
            throw ProviderError.operationFailed(
                "Could not create \(url.lastPathComponent): \(error.localizedDescription)")
        }
        host.containerContentsChanged(request.destination.uri)
        host.log(.info, "Created folder: \(url.path)")
        guard let created = classify(url) else {
            throw ProviderError.unresolvable(ObjectURI(fileURL: url))
        }
        return .native(created)
    }

    public func templateProductIcon(for template: WPObject, size: CGFloat) async -> NSImage? {
        guard template.capabilities.contains(.template),
            template.className == FileSystemClassName.folder
        else { return nil }
        return await FSFolder(url: URL(filePath: "/"), title: "").icon(size: size)
    }

    public func dropProposal(
        for source: WPObject, into container: WPObject & WPContainer
    ) async -> DropOperation {
        guard source.capabilities.contains(.template),
            source.className == FileSystemClassName.folder,
            container is WPFileSystem
        else { return .notAllowed }
        return .createFromTemplate
    }

    /// Renames any non-template filesystem object (files and folders), gated on
    /// `.rename` by the shell (ADR-0027 generalized this beyond the original
    /// inline-edit-only slice-08 scope). Template objects and the Templates and
    /// Drives system folders remain immutable and are refused here.
    public func rename(_ object: WPObject, to newName: String) async throws -> WPObject {
        guard !object.capabilities.contains(.template),
            object.className != FileSystemClassName.templatesFolder,
            object.className != FileSystemClassName.drivesFolder,
            let fileObject = object as? WPFileSystem
        else {
            throw ProviderError.unsupportedOperation("rename")
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), trimmed != ".", trimmed != ".." else {
            throw ProviderError.operationFailed("\"\(newName)\" is not a valid name.")
        }
        let source = fileObject.fileURL
        let destination = source.deletingLastPathComponent().appendingPathComponent(trimmed)
        guard destination.standardizedFileURL != source.standardizedFileURL else { return object }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw ProviderError.operationFailed("\"\(trimmed)\" already exists.")
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            throw ProviderError.operationFailed(
                "Could not rename to \(trimmed): \(error.localizedDescription)")
        }
        guard let renamed = classify(destination) else {
            throw ProviderError.unresolvable(ObjectURI(fileURL: destination))
        }
        host.containerContentsChanged(ObjectURI(fileURL: destination.deletingLastPathComponent()))
        return renamed
    }

    private func uniqueChildURL(in parent: URL, baseName: String) -> URL {
        var candidate = parent.appendingPathComponent(baseName, isDirectory: true)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = parent.appendingPathComponent("\(baseName) \(counter)", isDirectory: true)
            counter += 1
        }
        return candidate
    }

    public func beginObserving(_ container: WPObject & WPContainer) async {
        guard let folder = container as? WPFileSystem else { return }
        let host = self.host
        watcher.beginWatching(url: folder.fileURL, uri: container.uri) { uri in
            host.containerContentsChanged(uri)
        }
        if container is FSDrivesFolder {
            await volumeObserver.beginObserving(uri: container.uri) { uri in
                host.containerContentsChanged(uri)
            }
        }
        host.log(.debug, "Watching \(folder.fileURL.path) for changes")
    }

    public func endObserving(_ container: WPObject & WPContainer) async {
        watcher.endWatching(uri: container.uri)
        if container is FSDrivesFolder {
            await volumeObserver.endObserving(uri: container.uri)
        }
        host.log(.debug, "Stopped watching \(container.uri)")
    }
}

public final class FileSystemPlugin: NSObject, ProviderPlugin {
    public static let apiVersion = WPSKitInfo.apiVersion

    public func makeProvider(host: any ProviderHost) -> any ObjectProvider {
        host.log(.info, "FileSystem provider instantiated")
        return FileSystemObjectProvider(host: host)
    }
}
