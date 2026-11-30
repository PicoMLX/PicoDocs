#if canImport(CoreGraphics)
import Foundation
import SwiftSoup

/// A document's structured OCR pages share the renderer's byte and line limits.
struct OCRMarkdown {
    private var inputBudget = DocumentRenderer.InputBudget()
    private var outputBudget = DocumentRenderer.InputBudget()

    mutating func project(_ result: OCRResult) throws -> (text: String, structured: Bool) {
        guard let source = result.markdown else {
            return (result.text.trimmingCharacters(in: .whitespacesAndNewlines), false)
        }
        try inputBudget.append(source)
        let sourceText = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sourceText.isEmpty else { return ("", true) }

        let text = try Self.stripRawHTML(sourceText)
        let html = try DocumentRenderer.render(ConverterResult(sections: [.init(markdown: text)]), to: .html)
        try Task.checkCancellation()
        let document = try SwiftSoup.parse(html)
        guard let body = document.body() else { return ("", true) }

        // OCR supplies no image bytes. No reference may reach a downstream
        // Markdown viewer that could resolve or fetch it.
        _ = try body.select("img").remove()
        for link in try body.select("a[href]") {
            let href = try Parser.unescapeEntities(link.attr("href"), true)
            if !DocumentRenderer.isSafeURL(href, isImage: false) { _ = try link.removeAttr("href") }
        }
        let markdown = HTMLToMarkdown.convert(element: body)
        if !markdown.isEmpty { try outputBudget.append(markdown) }
        return (markdown, true)
    }

    private static func stripRawHTML(_ text: String) throws -> String {
        guard text.contains("<") else { return text }
        let fragment = try SwiftSoup.parseBodyFragment(text)
        _ = try fragment.select("script, style, iframe, object, embed, template, noscript, svg").remove()
        return try fragment.body()?.text(trimAndNormaliseWhitespace: false) ?? ""
    }
}
#endif
