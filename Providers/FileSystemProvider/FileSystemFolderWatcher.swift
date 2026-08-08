import Foundation
import WPSKit

/// Watches open folders for external changes with one kqueue-backed dispatch
/// source per folder. Change bursts (unzip, large copies) are coalesced with a
/// short debounce before the change callback fires.
final class FileSystemFolderWatcher: @unchecked Sendable {
    private struct Watch {
        let source: DispatchSourceFileSystemObject
        var pending: DispatchWorkItem?
    }

    private let lock = NSLock()
    private var watches: [ObjectURI: Watch] = [:]
    private let queue = DispatchQueue(label: "org.wps.provider.filesystem.watcher", qos: .utility)
    private let debounceInterval: DispatchTimeInterval = .milliseconds(300)

    func beginWatching(
        url: URL, uri: ObjectURI, onChange: @escaping @Sendable (ObjectURI) -> Void
    ) {
        endWatching(uri: uri)

        let descriptor = open(url.path, O_EVTONLY)
        guard descriptor >= 0 else { return }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .link, .attrib],
            queue: queue)
        source.setCancelHandler {
            close(descriptor)
        }
        source.setEventHandler { [weak self] in
            self?.scheduleChange(uri: uri, onChange: onChange)
        }

        lock.lock()
        watches[uri] = Watch(source: source, pending: nil)
        lock.unlock()
        source.resume()
    }

    func endWatching(uri: ObjectURI) {
        lock.lock()
        let watch = watches.removeValue(forKey: uri)
        lock.unlock()
        watch?.pending?.cancel()
        watch?.source.cancel()
    }

    private func scheduleChange(
        uri: ObjectURI, onChange: @escaping @Sendable (ObjectURI) -> Void
    ) {
        let work = DispatchWorkItem {
            onChange(uri)
        }
        lock.lock()
        if var watch = watches[uri] {
            watch.pending?.cancel()
            watch.pending = work
            watches[uri] = watch
        }
        lock.unlock()
        queue.asyncAfter(deadline: .now() + debounceInterval, execute: work)
    }
}

