import Foundation
import WPSKit

/// The two app-side seams `WPSearchService` is constructed with (`37 §4`). They
/// live here rather than in the service so the service file itself reaches only
/// the kit and can be compiled into the test bundle, which knows nothing about
/// `ProviderRegistry` or the app's host bridge.

/// The live provider registry, behind the service's lookup protocol.
struct SearchProviderRegistryAdapter: WPSearchProviderLookup {
    let registry: ProviderRegistry

    func provider(id: String) -> (any ObjectProvider)? { registry.provider(id: id) }
    var allProviders: [any ObjectProvider] { registry.allProviders }
}

/// Search progress reported through the shell's own `ProviderHost`, so it lands
/// in the same container-activity bar a provider enumeration uses — providers
/// only ever *update* the token the service owns (`37 §6`).
struct SearchHostActivitySink: WPSearchActivitySink {
    let host: any ProviderHost

    func begin(for uri: ObjectURI, message: String) -> ProviderActivityToken {
        host.beginContainerActivity(for: uri, message: message)
    }

    func update(_ token: ProviderActivityToken, message: String) {
        host.updateContainerActivity(token, message: message)
    }

    func end(_ token: ProviderActivityToken) {
        host.endContainerActivity(token)
    }
}
