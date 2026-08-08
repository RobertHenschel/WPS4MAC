import AppKit
import WPSKit

private final class WPSFilePromiseCompletion: @unchecked Sendable {
    let call: (Error?) -> Void

    init(_ call: @escaping (Error?) -> Void) {
        self.call = call
    }
}

@MainActor
final class WPSFilePromiseDragWriter: NSObject, NSFilePromiseProviderDelegate {
    let promise: WPSFilePromise
    private let operationQueue: OperationQueue

    init(promise: WPSFilePromise) {
        self.promise = promise
        let queue = OperationQueue()
        queue.name = "org.wps.file-promise.\(UUID().uuidString)"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        operationQueue = queue
        super.init()
    }

    func makeProvider() -> NSFilePromiseProvider {
        let provider = NSFilePromiseProvider(fileType: promise.contentType, delegate: self)
        // NSFilePromiseProvider.delegate is weak. Its userInfo is strong and
        // lives for the provider/drag lifetime, so use it to retain the writer.
        provider.userInfo = self
        return provider
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String
    ) -> String {
        promise.fileName
    }

    nonisolated func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
        completionHandler: @escaping (Error?) -> Void
    ) {
        let promise = self.promise
        let completion = WPSFilePromiseCompletion(completionHandler)
        Task {
            do {
                try await promise.write(to: url)
                completion.call(nil)
            } catch {
                completion.call(error)
            }
        }
    }

    nonisolated func operationQueue(
        for filePromiseProvider: NSFilePromiseProvider
    ) -> OperationQueue {
        operationQueue
    }
}

enum WPSFilePromisePasteboard {
    static var readableTypes: [NSPasteboard.PasteboardType] {
        NSFilePromiseReceiver.readableDraggedTypes.map {
            NSPasteboard.PasteboardType(rawValue: $0)
        }
    }

    static func receivers(from pasteboard: NSPasteboard) -> [NSFilePromiseReceiver] {
        (pasteboard.readObjects(
            forClasses: [NSFilePromiseReceiver.self], options: nil
        ) as? [NSFilePromiseReceiver]) ?? []
    }

    /// AppKit invokes promise readers on the supplied operation queue. Keep
    /// that callback nonisolated and explicitly hop to the main actor before
    /// touching window/controller state.
    static func receiverCallback(
        _ completion: @escaping @MainActor @Sendable (String?) -> Void
    ) -> @Sendable (URL, Error?) -> Void {
        { _, error in
            let message = error?.localizedDescription
            Task { @MainActor in
                completion(message)
            }
        }
    }
}
