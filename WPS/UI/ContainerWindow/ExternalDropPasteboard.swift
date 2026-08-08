import AppKit
import UniformTypeIdentifiers
import WPSKit

struct ExternalDropProposal: Sendable {
    let candidateIndex: Int
    let operation: DropOperation
}

enum ExternalDropPasteboard {
    static let registeredTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .png, .init("public.jpeg"), .tiff,
        WPSPasteboardType.mailAddress, .URL, .string,
    ]
    static let imageByteCap = 20 * 1024 * 1024
    private static let imageDataTypes: [NSPasteboard.PasteboardType] = [
        .png, .init("public.jpeg"), .tiff,
    ]

    /// Hover returns a typed image sentinel with empty bytes. Drop performs the
    /// bounded read and decode, so a provider never ingests hover-time data.
    static func candidates(from pasteboard: NSPasteboard, readImageData: Bool) -> [ExternalDropContent] {
        var candidates: [ExternalDropContent] = []
        let suggestedName = pasteboard.string(forType: .init("public.url-name"))

        if let fileURL = NSURL(from: pasteboard) as URL?, fileURL.isFileURL,
           isImageFile(fileURL), fileIsWithinCap(fileURL)
        {
            if readImageData {
                if let data = try? Data(contentsOf: fileURL, options: [.mappedIfSafe]),
                   data.count <= imageByteCap, NSImage(data: data) != nil {
                    candidates.append(.image(
                        data: data, suggestedName: fileURL.lastPathComponent))
                }
            } else {
                candidates.append(.image(
                    data: Data(), suggestedName: fileURL.lastPathComponent))
            }
        } else if let type = pasteboard.availableType(from: imageDataTypes) {
            if readImageData {
                if let data = pasteboard.data(forType: type),
                   !data.isEmpty, data.count <= imageByteCap, NSImage(data: data) != nil {
                    candidates.append(.image(data: data, suggestedName: suggestedName))
                }
            } else {
                candidates.append(.image(data: Data(), suggestedName: suggestedName))
            }
        }

        // Structured mail addresses rank above url/text and below image: an
        // address pill also writes a `.string` fallback for external apps, and
        // decoding that back into a candidate would lose the display name the
        // structured payload carries (`40 §8.4`).
        if let data = pasteboard.data(forType: WPSPasteboardType.mailAddress),
           let payload = try? JSONDecoder().decode(MailAddressDragPayload.self, from: data)
        {
            candidates.append(.mailAddress(payload))
        }

        if let rawURL = pasteboard.string(forType: .URL), let url = URL(string: rawURL) {
            candidates.append(.url(url, title: suggestedName))
        } else if let url = NSURL(from: pasteboard) as URL?, !url.isFileURL {
            candidates.append(.url(url, title: suggestedName))
        }
        if let string = pasteboard.string(forType: .string), !string.isEmpty {
            candidates.append(.text(string))
        }
        return candidates
    }

    private static func isImageFile(_ url: URL) -> Bool {
        guard let type = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)
        else { return false }
        return type.conforms(to: .image)
    }

    private static func fileIsWithinCap(_ url: URL) -> Bool {
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            return false
        }
        return size <= imageByteCap
    }
}
