import Foundation

/// Stable internal identity of an object, provider-qualified.
/// Examples: `file:///Users/example/Documents`, `shadow://object/4C5D...`.
/// The URI is an identity string, not necessarily a URL another app can open.
public struct ObjectURI: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(fileURL: URL) {
        // Normalize away the trailing slash directory URLs carry, so the same
        // path yields the same identity regardless of how the URL was built.
        var raw = fileURL.standardizedFileURL.absoluteString
        if raw.hasSuffix("/") && raw != "file:///" {
            raw.removeLast()
        }
        self.rawValue = raw
    }

    /// The URI scheme, e.g. `file`, `shadow`, `wps`.
    public var scheme: String? {
        guard let range = rawValue.range(of: "://") else { return nil }
        return String(rawValue[rawValue.startIndex..<range.lowerBound])
    }

    /// The file URL for `file:` URIs, nil otherwise.
    public var fileURL: URL? {
        guard scheme == "file", let url = URL(string: rawValue), url.isFileURL else { return nil }
        return url
    }

    public var description: String { rawValue }
}

public extension ObjectURI {
    /// Record identifier carried by `wps://abstract/<record-id>`. Provider
    /// ownership is deliberately not inferred from this shell identity scheme.
    var abstractRecordID: String? {
        guard scheme?.lowercased() == "wps",
              let components = URLComponents(string: rawValue),
              components.host?.lowercased() == "abstract"
        else { return nil }
        let encoded = components.percentEncodedPath.drop(while: { $0 == "/" })
        guard !encoded.isEmpty else { return nil }
        return String(encoded).removingPercentEncoding
    }
}
