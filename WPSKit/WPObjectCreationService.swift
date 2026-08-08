import Darwin
import Foundation

public typealias WPProviderIDResolver =
    @Sendable (String) async -> (any ObjectProvider)?
public typealias WPFilesystemHandleWriter =
    @Sendable (WPFileSystem, WPHandle) throws -> Void

/// Routes template creation by the product class descriptor's provider ID and
/// persists only abstract drafts. Destination providers never create a foreign
/// provider's product.
public actor WPObjectCreationService {
    private let classManager: WPClassManager
    private let handleRegistry: WPHandleRegistry
    private let abstractObjects: WPAbstractObjectService
    private let providerResolver: WPProviderIDResolver
    private let filesystemHandleWriter: WPFilesystemHandleWriter

    public init(
        classManager: WPClassManager,
        handleRegistry: WPHandleRegistry,
        abstractObjects: WPAbstractObjectService,
        providerResolver: @escaping WPProviderIDResolver,
        filesystemHandleWriter: @escaping WPFilesystemHandleWriter = { file, handle in
            var classInfo = try ExtendedAttributeStore.classInfo(at: file.fileURL)
            classInfo.className = file.className
            classInfo.handle = handle.rawValue
            try ExtendedAttributeStore.write(classInfo, at: file.fileURL)
        }
    ) {
        self.classManager = classManager
        self.handleRegistry = handleRegistry
        self.abstractObjects = abstractObjects
        self.providerResolver = providerResolver
        self.filesystemHandleWriter = filesystemHandleWriter
    }

    public func proposal(
        for template: WPObject,
        in destination: WPObject & WPContainer
    ) async -> DropOperation {
        guard template.capabilities.contains(.template),
              let descriptor = await classManager.descriptor(for: template.className),
              let provider = await providerResolver(descriptor.providerID)
        else { return .notAllowed }
        return await provider.dropProposal(for: template, into: destination)
    }

    /// Returns the created object for the runtime to place/select/rename, or
    /// `nil` when the provider fully handled the gesture itself and produced no
    /// placeable object (`WPObjectCreationResult.handled` — e.g. IMAP's "New
    /// Mail" template opening a compose window).
    public func create(
        from template: WPObject,
        in destination: WPObject & WPContainer,
        proposedName: String? = nil
    ) async throws -> WPObject? {
        guard template.capabilities.contains(.template) else {
            throw ProviderError.unsupportedOperation("create from template")
        }
        guard let descriptor = await classManager.descriptor(for: template.className),
              let provider = await providerResolver(descriptor.providerID)
        else { throw WPSRuntimeError.unknownClass(template.className) }

        let result = try await provider.createObject(WPObjectCreationRequest(
            className: template.className,
            template: template,
            destination: destination,
            proposedName: proposedName))
        switch result {
        case .native(let object):
            return object
        case .abstract(let draft):
            let destinationHandle = try await ensureHandle(for: destination)
            return try await abstractObjects.create(
                className: template.className,
                locationHandle: destinationHandle,
                state: WPAbstractStateEnvelope(
                    title: draft.title,
                    style: [],
                    providerPayload: draft.providerPayload))
        case .handled:
            return nil
        }
    }

    public func ensureHandle(for object: WPObject) async throws -> WPHandle {
        if let handle = object.handle { return handle }
        let identity: WPIdentity
        if let file = object as? WPFileSystem {
            let bookmark = try? file.fileURL.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil)
            identity = .fileSystem(
                bookmark: bookmark, path: file.fileURL.standardizedFileURL.path)
        } else if let abstract = object as? WPAbstract {
            identity = .abstract(recordID: abstract.recordID)
        } else {
            identity = .transient(uri: object.uri)
        }
        let handle = try await handleRegistry.mint(for: identity)
        if let file = object as? WPFileSystem {
            do {
                try filesystemHandleWriter(file, handle)
            } catch let error as NSError where Self.allowsRegistryOnlyHandle(error) {
                // Mounted read-only/non-EA media still receives a durable
                // registry bookmark. All other persistence errors remain fatal.
            }
        }
        return handle
    }

    private static func allowsRegistryOnlyHandle(_ error: NSError) -> Bool {
        guard error.domain == NSPOSIXErrorDomain else { return false }
        return [EROFS, ENOTSUP, EOPNOTSUPP, EPERM, EACCES]
            .contains(Int32(error.code))
    }
}
