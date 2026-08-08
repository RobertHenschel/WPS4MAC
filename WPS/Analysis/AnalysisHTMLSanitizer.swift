import Foundation

/// Formatted text only (`55 §7`, owner scope: "no javascript or images. Tables
/// are fine, so are bulleted lists and such").
///
/// **Allowlist, rebuild-don't-filter.** The input is tokenized and a *new*
/// document is emitted containing only what is explicitly permitted; nothing is
/// "removed" from the original string. That inversion is what makes the
/// guarantee statable: anything the tokenizer did not recognize as an allowed
/// tag is emitted as escaped **text**, so it cannot reach the web view as
/// markup, and the emitter closes what it opened, so unbalanced input cannot
/// smuggle an element through.
///
/// This is the real protection. The JS-off `WKWebView` and the CSP in
/// `documentSkeleton` are belt and braces on top of it, in that order.
enum AnalysisHTMLSanitizer {
    /// Emitted, with every attribute dropped except `§7`'s two.
    static let allowedElements: Set<String> = [
        "h1", "h2", "h3", "h4", "h5", "h6",
        "p", "br", "hr",
        "b", "strong", "i", "em", "u", "s", "del", "ins", "mark", "small",
        "sub", "sup", "code", "pre", "kbd", "blockquote",
        "ul", "ol", "li", "dl", "dt", "dd",
        "table", "thead", "tbody", "tfoot", "tr", "th", "td", "caption",
        "div", "span",
    ]

    /// Never emitted, **and their entire content is discarded** — the text
    /// inside a `<script>` or `<style>` is code, not prose, so unwrapping it
    /// would dump source into the report.
    static let discardedSubtrees: Set<String> = [
        "script", "style", "iframe", "svg", "math", "object", "embed",
        "form", "head", "title", "noscript", "template",
    ]

    /// Void elements: no closing tag, so nothing is ever pushed for them.
    private static let voidElements: Set<String> = ["br", "hr"]

    /// The only attributes that survive, and only on table cells, digits only.
    private static let allowedAttributes: Set<String> = ["colspan", "rowspan"]
    private static let attributeHosts: Set<String> = ["th", "td"]

    /// Elements removed outright: no content worth unwrapping.
    private static let removedElements: Set<String> = ["img", "input", "source", "track"]

    // MARK: - Entry point

    static func sanitize(_ html: String) -> String {
        var output = ""
        /// Allowed elements currently open, so the emitter can close exactly
        /// what it opened, in order.
        var open: [String] = []
        /// The discarded subtree we are inside, and its depth, so a nested
        /// `<script>` inside a `<script>` does not end it early.
        var discarding: (name: String, depth: Int)?

        var index = html.startIndex
        while index < html.endIndex {
            guard let tagStart = html[index...].firstIndex(of: "<") else {
                append(text: String(html[index...]), to: &output, discarding: discarding)
                break
            }
            append(
                text: String(html[index..<tagStart]), to: &output, discarding: discarding)

            guard let tagEnd = endOfTag(in: html, from: tagStart) else {
                // An unterminated `<` is text, not a tag — and escaping it is
                // what keeps a truncated `<script` from becoming one.
                append(
                    text: String(html[tagStart...]), to: &output, discarding: discarding)
                break
            }
            let raw = String(html[html.index(after: tagStart)..<tagEnd])
            index = html.index(after: tagEnd)

            // Comments, DOCTYPE and processing instructions: dropped entirely.
            if raw.hasPrefix("!") || raw.hasPrefix("?") { continue }

            let isClosing = raw.hasPrefix("/")
            let body = isClosing ? String(raw.dropFirst()) : raw
            guard let name = elementName(of: body) else { continue }

            if var current = discarding {
                if isClosing, name == current.name {
                    current.depth -= 1
                    discarding = current.depth <= 0 ? nil : current
                } else if !isClosing, name == current.name, !isSelfClosing(body) {
                    current.depth += 1
                    discarding = current
                }
                continue
            }

            if discardedSubtrees.contains(name) {
                if !isClosing, !isSelfClosing(body) { discarding = (name, 1) }
                continue
            }
            if removedElements.contains(name) { continue }

            guard allowedElements.contains(name) else {
                // Unknown, future, or deliberately unwrapped (`a`): the element
                // disappears, its inner content survives as content.
                continue
            }

            if isClosing {
                closeElement(name, open: &open, output: &output)
            } else if voidElements.contains(name) {
                output += "<\(name)>"
            } else if isSelfClosing(body) {
                // `<div/>` is not valid HTML for a non-void element; emitting a
                // matched empty pair keeps the output balanced.
                output += "<\(name)></\(name)>"
            } else {
                output += "<\(name)\(attributes(of: body, element: name))>"
                open.append(name)
            }
        }

        // Whatever the input left open, the emitter closes.
        while let name = open.popLast() { output += "</\(name)>" }
        return output
    }

    // MARK: - Document skeleton

    /// Wraps a sanitized fragment in the shell's own fixed document: a minimal
    /// readable stylesheet and a `default-src 'none'` CSP.
    ///
    /// The CSP is defence in depth, not the defence: nothing in the fragment can
    /// reference anything by the time it gets here, and the web view has
    /// JavaScript off besides.
    static func documentSkeleton(fragment: String) -> String {
        """
        <!DOCTYPE html>
        <html><head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" \
        content="default-src 'none'; style-src 'unsafe-inline'">
        <style>
        :root { color-scheme: light dark; }
        body {
          font: 13px -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif;
          margin: 12px 14px; line-height: 1.45;
        }
        h1, h2, h3, h4, h5, h6 { margin: 1em 0 0.4em; line-height: 1.25; }
        h1 { font-size: 1.45em; } h2 { font-size: 1.25em; } h3 { font-size: 1.1em; }
        h4, h5, h6 { font-size: 1em; }
        p, ul, ol, dl, blockquote, table { margin: 0.5em 0; }
        ul, ol { padding-left: 1.6em; }
        li { margin: 0.15em 0; }
        blockquote {
          margin-left: 0; padding-left: 0.8em;
          border-left: 3px solid rgba(128,128,128,0.4);
        }
        table { border-collapse: collapse; }
        th, td {
          border: 1px solid rgba(128,128,128,0.45);
          padding: 3px 7px; text-align: left; vertical-align: top;
        }
        th { font-weight: 600; background: rgba(128,128,128,0.12); }
        caption { caption-side: top; text-align: left; font-weight: 600; padding: 2px 0; }
        code, kbd, pre { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
        pre { white-space: pre-wrap; }
        hr { border: none; border-top: 1px solid rgba(128,128,128,0.4); margin: 0.9em 0; }
        </style>
        </head><body>
        \(fragment)
        </body></html>
        """
    }

    // MARK: - Tokenizing helpers

    /// The `>` closing this tag, respecting quoted attribute values so a `>`
    /// inside `title="a > b"` does not end it early.
    private static func endOfTag(
        in html: String, from start: String.Index
    ) -> String.Index? {
        var index = html.index(after: start)
        var quote: Character?
        while index < html.endIndex {
            let character = html[index]
            if let active = quote {
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
            index = html.index(after: index)
        }
        return nil
    }

    private static func elementName(of body: String) -> String? {
        let name = body.prefix { $0.isLetter || $0.isNumber }.lowercased()
        return name.isEmpty ? nil : name
    }

    private static func isSelfClosing(_ body: String) -> Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("/")
    }

    /// `colspan`/`rowspan` on `th`/`td`, digits only — everything else,
    /// including every `on*` handler, `style`, `class` and `id`, is dropped by
    /// simply never being read.
    private static func attributes(of body: String, element: String) -> String {
        guard attributeHosts.contains(element) else { return "" }
        var result = ""
        for attribute in allowedAttributes {
            guard let value = value(of: attribute, in: body),
                  !value.isEmpty, value.count <= 4,
                  value.allSatisfy(\.isNumber)
            else { continue }
            result += " \(attribute)=\"\(value)\""
        }
        return result
    }

    private static func value(of attribute: String, in body: String) -> String? {
        let lowered = body.lowercased()
        var searchStart = lowered.startIndex
        while let range = lowered.range(
            of: attribute, range: searchStart..<lowered.endIndex)
        {
            searchStart = range.upperBound
            // A real attribute, not the tail of another name (`data-colspan`).
            let beforeIsBoundary = range.lowerBound == lowered.startIndex
                || !lowered[lowered.index(before: range.lowerBound)].isLetter
            guard beforeIsBoundary else { continue }
            var index = range.upperBound
            while index < lowered.endIndex, lowered[index] == " " {
                index = lowered.index(after: index)
            }
            guard index < lowered.endIndex, lowered[index] == "=" else { continue }
            index = lowered.index(after: index)
            while index < lowered.endIndex, lowered[index] == " " {
                index = lowered.index(after: index)
            }
            guard index < lowered.endIndex else { return nil }
            let quote = lowered[index]
            if quote == "\"" || quote == "'" {
                let valueStart = lowered.index(after: index)
                guard let end = lowered[valueStart...].firstIndex(of: quote) else {
                    return nil
                }
                return String(body[valueStart..<end])
            }
            let end = lowered[index...].firstIndex { $0 == " " || $0 == "/" }
                ?? lowered.endIndex
            return String(body[index..<end])
        }
        return nil
    }

    /// Closes `name` and everything opened inside it, so `<b><i></b>` cannot
    /// leave an `<i>` dangling. A close tag with no matching open is ignored.
    private static func closeElement(
        _ name: String, open: inout [String], output: inout String
    ) {
        guard let position = open.lastIndex(of: name) else { return }
        while open.count > position {
            output += "</\(open.removeLast())>"
        }
    }

    private static func append(
        text: String, to output: inout String, discarding: (name: String, depth: Int)?
    ) {
        guard discarding == nil, !text.isEmpty else { return }
        output += escape(text)
    }

    /// Re-escaped on emission: a `<script>` that arrived as *text* stays text.
    ///
    /// A **well-formed entity passes through unchanged** — escaping its `&`
    /// would render `&amp;` as the literal five characters, and a report about
    /// mail subjects is full of ampersands. A bare `&` is still escaped, so the
    /// output is always valid.
    private static func escape(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            switch character {
            case "&":
                if let entity = entity(in: text, at: index) {
                    result += entity
                    index = text.index(index, offsetBy: entity.count)
                    continue
                }
                result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            default: result.append(character)
            }
            index = text.index(after: index)
        }
        return result
    }

    /// `&name;` or `&#123;` / `&#x1F;` starting at `index`, or nil for a bare
    /// ampersand. Bounded so a stray `&` in a long line is not scanned to the
    /// end of the document.
    private static func entity(in text: String, at index: String.Index) -> String? {
        let limit = text.index(index, offsetBy: 12, limitedBy: text.endIndex)
            ?? text.endIndex
        var scan = text.index(after: index)
        var isNumeric = false
        if scan < limit, text[scan] == "#" {
            isNumeric = true
            scan = text.index(after: scan)
        }
        var length = 0
        while scan < limit {
            let character = text[scan]
            if character == ";" {
                guard length > 0 else { return nil }
                return String(text[index...scan])
            }
            let valid = isNumeric
                ? (character.isNumber || character == "x" || character == "X"
                    || character.isHexDigit)
                : character.isLetter || character.isNumber
            guard valid else { return nil }
            length += 1
            scan = text.index(after: scan)
        }
        return nil
    }
}
