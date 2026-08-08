import AppKit
import Foundation
import OSLog
import WPSKit

@MainActor
final class ProviderPluginLoader {
    struct LoadFailure {
        let bundleName: String
        let reason: String
    }

    private let logger = Logger(subsystem: "org.wps.app", category: "plugin-loader")
    private(set) var failures: [LoadFailure] = []

    private var searchLocations: [URL] {
        var locations: [URL] = []
        if let builtIn = Bundle.main.builtInPlugInsURL {
            locations.append(builtIn)
        }
        locations.append(
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/WPS2/Providers"))
        return locations
    }

    func loadAll(
        into registry: ProviderRegistry,
        classManager: WPClassManager,
        handleRegistry: WPHandleRegistry,
        abstractObjects: WPAbstractObjectService,
        store: WPINIStore,
        onContainerChange: @escaping @Sendable (ObjectURI) -> Void,
        onActivityChange: @escaping @Sendable (ProviderActivityToken, String?) -> Void,
        onOperationChange: @escaping @Sendable (
            ProviderOperationToken, ProviderOperationUpdate?, (@Sendable () -> Void)?) -> Void,
        directory: ProviderDirectoryRouting? = nil,
        objectOpener: @escaping @Sendable (ObjectURI) async -> Void = { _ in }
    ) async {
        failures = []
        for location in searchLocations {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: location,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])) ?? []
            for bundleURL in contents
            where bundleURL.pathExtension == "wpsprovider" {
                await load(
                    bundleURL: bundleURL,
                    into: registry,
                    classManager: classManager,
                    handleRegistry: handleRegistry,
                    abstractObjects: abstractObjects,
                    store: store,
                    onContainerChange: onContainerChange,
                    onActivityChange: onActivityChange,
                    onOperationChange: onOperationChange,
                    directory: directory,
                    objectOpener: objectOpener)
            }
        }
    }

    private func load(
        bundleURL: URL,
        into registry: ProviderRegistry,
        classManager: WPClassManager,
        handleRegistry: WPHandleRegistry,
        abstractObjects: WPAbstractObjectService,
        store: WPINIStore,
        onContainerChange: @escaping @Sendable (ObjectURI) -> Void,
        onActivityChange: @escaping @Sendable (ProviderActivityToken, String?) -> Void,
        onOperationChange: @escaping @Sendable (
            ProviderOperationToken, ProviderOperationUpdate?, (@Sendable () -> Void)?) -> Void,
        directory: ProviderDirectoryRouting? = nil,
        objectOpener: @escaping @Sendable (ObjectURI) async -> Void = { _ in }
    ) async {
        let name = bundleURL.lastPathComponent
        guard let bundle = Bundle(url: bundleURL) else {
            record(name, "Not a loadable bundle.")
            return
        }
        guard let declaredVersion = bundle.object(
            forInfoDictionaryKey: WPSKitInfo.apiVersionKey) as? Int
        else {
            record(name, "Missing \(WPSKitInfo.apiVersionKey) in Info.plist.")
            return
        }
        guard declaredVersion == WPSKitInfo.apiVersion else {
            record(
                name,
                "Requires provider API version \(declaredVersion); "
                    + "this app provides version \(WPSKitInfo.apiVersion).")
            return
        }
        guard bundle.load() else {
            record(name, "The bundle's code could not be loaded.")
            return
        }
        guard let principal = bundle.principalClass as? NSObject.Type else {
            record(name, "Missing or invalid principal class.")
            return
        }
        guard let pluginType = principal as? (NSObject & ProviderPlugin).Type else {
            record(name, "Principal class does not conform to ProviderPlugin.")
            return
        }
        guard pluginType.apiVersion == WPSKitInfo.apiVersion else {
            record(
                name,
                "Compiled against provider API version \(pluginType.apiVersion); "
                    + "this app provides version \(WPSKitInfo.apiVersion).")
            return
        }

        let providerID =
            bundle.object(forInfoDictionaryKey: WPSKitInfo.providerIDKey) as? String
            ?? bundle.bundleIdentifier ?? name
        let host = Self.makeHost(
            providerID: providerID,
            classManager: classManager,
            handleRegistry: handleRegistry,
            abstractObjects: abstractObjects,
            store: store,
            onContainerChange: onContainerChange,
            onActivityChange: onActivityChange,
            onOperationChange: onOperationChange,
            directory: directory,
            objectOpener: objectOpener)
        let plugin = pluginType.init()
        let provider = plugin.makeProvider(host: host)
        for descriptor in provider.providerClasses() {
            await classManager.register(descriptor)
        }
        registry.register(provider)
        logger.info("Loaded provider \(providerID, privacy: .public) from \(name, privacy: .public)")
    }

    /// The built-in shell provider needs the exact same host bridge as a
    /// dynamically loaded provider. Keep the construction here rather than
    /// creating a parallel host implementation in `WorkspaceController`.
    static func makeHost(
        providerID: String,
        classManager: WPClassManager,
        handleRegistry: WPHandleRegistry,
        abstractObjects: WPAbstractObjectService,
        store: WPINIStore? = nil,
        onContainerChange: @escaping @Sendable (ObjectURI) -> Void,
        onActivityChange: @escaping @Sendable (ProviderActivityToken, String?) -> Void,
        onOperationChange: @escaping @Sendable (
            ProviderOperationToken, ProviderOperationUpdate?, (@Sendable () -> Void)?) -> Void,
        directory: ProviderDirectoryRouting? = nil,
        objectOpener: @escaping @Sendable (ObjectURI) async -> Void = { _ in }
    ) -> AppProviderHost {
        AppProviderHost(
            providerID: providerID,
            onContainerChange: onContainerChange,
            onActivityChange: onActivityChange,
            onOperationChange: onOperationChange,
            handleResolver: { identity in
                do { return try await handleRegistry.mint(for: identity) }
                catch { preconditionFailure("WPS handle registry is unwritable: \(error)") }
            },
            abstractStateReader: { recordID in
                try await abstractObjects.state(for: recordID)
            },
            abstractPayloadWriter: { recordID, payload in
                _ = try await abstractObjects.replacePayload(recordID: recordID, with: payload)
            },
            filesystemHandleRebinder: { handle, oldURI, identity in
                try await handleRegistry.rebind(handle, to: identity)
                await classManager.makeDormant(oldURI)
            },
            // Ownership is enforced here, not in the store: a provider may only
            // enumerate classes it registered itself, so the rule that providers
            // cannot reach the registry or each other's objects survives this
            // seam (`37 §8.1`). Which records count as *configured* — templates
            // never do — belongs to the service, so every adopter inherits the
            // same answer (`44 §13`, ADR-0135).
            abstractRecordEnumerator: { className in
                guard store != nil else { return [] }
                guard await classManager.descriptor(for: className)?.providerID == providerID
                else { return [] }
                return try await abstractObjects.configuredRecordSummaries(ofClass: className)
            },
            directory: directory,
            objectOpener: objectOpener)
    }

    private func record(_ bundleName: String, _ reason: String) {
        failures.append(LoadFailure(bundleName: bundleName, reason: reason))
        logger.error("Skipped \(bundleName, privacy: .public): \(reason, privacy: .public)")
    }

    func presentFailuresIfNeeded() {
        guard !failures.isEmpty else { return }
        let alert = NSAlert()
        alert.messageText = "Some provider plugins could not be loaded"
        alert.informativeText = failures
            .map { "\($0.bundleName): \($0.reason)" }
            .joined(separator: "\n")
        alert.alertStyle = .warning
        alert.runModal()
    }
}
