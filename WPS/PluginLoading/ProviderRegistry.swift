import Foundation
import WPSKit

@MainActor
final class ProviderRegistry {
    private var providersByID: [String: any ObjectProvider] = [:]
    private var providersByScheme: [String: any ObjectProvider] = [:]

    func register(_ provider: any ObjectProvider) {
        providersByID[provider.providerID] = provider
        for scheme in provider.uriSchemes {
            providersByScheme[scheme.lowercased()] = provider
        }
    }

    func provider(id: String) -> (any ObjectProvider)? {
        providersByID[id]
    }

    func provider(for uri: ObjectURI) -> (any ObjectProvider)? {
        guard let scheme = uri.scheme else { return nil }
        return providersByScheme[scheme.lowercased()]
    }

    func provider(for object: WPObject) -> (any ObjectProvider)? {
        providersByID[object.providerID]
    }

    func provider(for identity: WPIdentity) -> (any ObjectProvider)? {
        switch identity {
        case .fileSystem:
            return providersByScheme["file"]
        case .transient(let uri):
            return provider(for: uri)
        case .abstract:
            return nil
        }
    }

    func defaultClassName(for identity: WPIdentity) async throws -> String {
        guard let provider = provider(for: identity) else {
            throw WPSRuntimeError.classNameUnresolved(identity)
        }
        return try await provider.awaken(identity, handle: nil).className
    }

    var allProviders: [any ObjectProvider] {
        Array(providersByID.values)
    }

    var isEmpty: Bool { providersByID.isEmpty }
}

