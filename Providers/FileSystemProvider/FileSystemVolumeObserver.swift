import AppKit
import WPSKit

/// Reference-counted bridge from NSWorkspace's volume notification center to
/// the provider's ordinary container-invalidation callback.
final class FileSystemVolumeObserver: @unchecked Sendable {
    private var referenceCounts: [ObjectURI: Int] = [:]
    private var callbacks: [ObjectURI: @Sendable (ObjectURI) -> Void] = [:]
    private var tokens: [NSObjectProtocol] = []

    func beginObserving(
        uri: ObjectURI,
        onChange: @escaping @Sendable (ObjectURI) -> Void
    ) async {
        await MainActor.run { beginObservingOnMain(uri: uri, onChange: onChange) }
    }

    @MainActor
    private func beginObservingOnMain(
        uri: ObjectURI,
        onChange: @escaping @Sendable (ObjectURI) -> Void
    ) {
        referenceCounts[uri, default: 0] += 1
        callbacks[uri] = onChange
        guard tokens.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ]
        tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                Task { @MainActor in self?.invalidateAll() }
            }
        }
    }

    func endObserving(uri: ObjectURI) async {
        await MainActor.run { endObservingOnMain(uri: uri) }
    }

    @MainActor
    private func endObservingOnMain(uri: ObjectURI) {
        guard let count = referenceCounts[uri] else { return }
        if count > 1 {
            referenceCounts[uri] = count - 1
        } else {
            referenceCounts[uri] = nil
            callbacks[uri] = nil
        }
        guard referenceCounts.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        for token in tokens { center.removeObserver(token) }
        tokens.removeAll()
    }

    @MainActor
    private func invalidateAll() {
        for (uri, callback) in callbacks { callback(uri) }
    }

    func referenceCount(for uri: ObjectURI) async -> Int {
        await MainActor.run { referenceCounts[uri] ?? 0 }
    }
}
