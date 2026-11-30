#if canImport(CoreGraphics)
import Foundation
import SwiftSoup

/// A document's structured OCR pages share the renderer's byte and line limits.
struct OCRMarkdown {
    private var inputBudget = DocumentRenderer.InputBudget()
    private var outputBudget = DocumentRenderer.InputBudget()

    mutating func project(_ result: OCRResult, pageNumber: Int) throws -> (text: String, structured: Bool) {
        guard let source = result.markdown else {
            return (result.text.trimmingCharacters(in: .whitespacesAndNewlines), false)
        }
        try inputBudget.append(source)
        let sourceText = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceText.isEmpty else { return ("", true) }

        let input = ConverterResult(sections: [.init(markdown: sourceText)])
        let html = try DocumentRenderer.renderHTML(input, projectInlineMarkup: Self.projectInlineMarkup)
        try Task.checkCancellation()
        let document = try SwiftSoup.parse(html)
        guard let body = document.body() else { return ("", true) }

        // OCR supplies no image bytes. No reference may reach a downstream
        // Markdown viewer that could resolve or fetch it.
        _ = try body.select((Self.discardedTags + ["img"]).joined(separator: ", ")).remove()
        // OCR pages can independently reuse the same label. Scope the
        // renderer-generated definitions and their fragment links to this page.
        var footnoteTargets: [String: String] = [:]
        for note in try body.select("section.footnotes > ol > li[id]") {
            let target = try note.attr("id")
            guard target.hasPrefix("fn-"), target.count > 3 else { continue }
            let scoped = "fn-ocr-\(pageNumber)-\(target.dropFirst(3))"
            footnoteTargets[target] = scoped
            _ = try note.attr("id", scoped)
        }
        for link in try body.select("a[href]") {
            let href = try link.attr("href")
            let decoded = try Parser.unescapeEntities(href, true)
            if !DocumentRenderer.isSafeURL(decoded, isImage: false) {
                _ = try link.removeAttr("href")
            } else if href.hasPrefix("#"), let target = footnoteTargets[String(href.dropFirst())] {
                _ = try link.attr("href", "#" + target)
            }
        }
        let markdown = HTMLToMarkdown.convert(element: body, ocrProjection: true)
        if !markdown.isEmpty { try outputBudget.append(markdown) }
        return (markdown, true)
    }

    private static let discardedTags = ["script", "style", "iframe", "object", "embed", "template", "noscript", "svg"]
    private static let rawMarkup = try! NSRegularExpression(
        pattern: #"<!--|-->|<(/?)([A-Za-z][A-Za-z0-9:-]*)(?=[\s/>])(?:[^<>"']|"[^"<]*"|'[^'<]*')*>"#
    )

    /// The renderer has already protected Markdown code, escapes, and links.
    /// Keep only inert tag delimiters for the DOM pass to discard entire elements.
    private static func projectInlineMarkup(_ text: String, maximumBytes: Int) throws -> String {
        guard text.contains("<") || text.contains("-->") else {
            return try DocumentRenderer.boundedEscapeHTML(text, maximumBytes: maximumBytes)
        }
        let source = text as NSString
        var output = ""
        var offset = 0
        var remaining = maximumBytes
        var failure: Error?

        func append(_ value: String, escaped: Bool) throws {
            let fragment = escaped ? try DocumentRenderer.boundedEscapeHTML(value, maximumBytes: remaining) : value
            let bytes = fragment.utf8.count
            guard bytes <= remaining else { throw PicoDocsError.fileCorrupted }
            remaining -= bytes
            output += fragment
        }

        rawMarkup.enumerateMatches(in: text, range: NSRange(location: 0, length: source.length)) { match, _, stop in
            guard let match else { return }
            let nameRange = match.range(at: 2)
            let token = source.substring(with: match.range)
            var delimiters = token
            if nameRange.location != NSNotFound {
                let name = source.substring(with: nameRange).lowercased()
                let slash = source.substring(with: match.range(at: 1))
                let discard = discardedTags.contains(name)
                let bareTag = match.range.length == 2 + nameRange.length + slash.utf16.count
                // Unknown bare angle placeholders such as <account> are text.
                if bareTag && !discard && (try? Tag.valueOf(name))?.isKnownTag() != true { return }
                delimiters = discard && !token.hasSuffix("/>") ? "<\(slash)\(name)>" : ""
            }
            do {
                try Task.checkCancellation()
                try append(source.substring(with: NSRange(location: offset, length: match.range.location - offset)), escaped: true)
                try append(delimiters, escaped: false)
                offset = NSMaxRange(match.range)
            } catch {
                failure = error
                stop.pointee = true
            }
        }
        if let failure { throw failure }
        try append(source.substring(from: offset), escaped: true)
        return output
    }
}
#endif
