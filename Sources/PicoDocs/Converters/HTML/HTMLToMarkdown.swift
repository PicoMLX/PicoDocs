//
//  HTMLToMarkdown.swift
//  PicoDocs
//
//  Converts an HTML document to Markdown by walking the SwiftSoup DOM directly —
//  no NSAttributedString round-trip (which was lossy and main-thread-bound).
//  Synchronous and Sendable-friendly; reused by the EPUB converter later.
//

import Foundation
import SwiftSoup

enum HTMLToMarkdown {

    /// Parses `html` and renders its `<body>` to Markdown, returning the document
    /// title (from `<title>`) when present. `baseURI` resolves relative links.
    static func convert(html: String, baseURI: String? = nil) throws -> (title: String?, markdown: String) {
        let document = try SwiftSoup.parse(html, baseURI ?? "")
        let title = (try? document.title()).flatMap { $0.isEmpty ? nil : $0 }
        let root: Node = document.body() ?? document
        var out = MarkdownOutput()
        renderChildren(of: root, into: &out)
        let markdown = normalizeBlankLines(out.text).trimmingCharacters(in: .whitespacesAndNewlines)
        return (title, markdown)
    }

    /// Renders an already-parsed `Element` (e.g. the body, or the subtree the
    /// Readability scorer selected) to Markdown. Relative links resolve against
    /// the element's owner-document base URI. `Document` is an `Element`, so the
    /// whole document can be passed too.
    ///
    /// Renders the element *itself*, not just its children, so a semantic root
    /// (e.g. a `<table>` chosen as the Readability top candidate) goes through
    /// the matching block handler rather than having its cells concatenated.
    static func convert(element: Element, ocrProjection: Bool = false) -> String {
        var out = MarkdownOutput()
        render(element, into: &out, ocrProjection: ocrProjection)
        return normalizeBlankLines(out.text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Walking

    private struct MarkdownOutput {
        var text = ""
        private(set) var endsInInlineTeX = false

        mutating func append(_ fragment: String, endsInInlineTeX: Bool = false) {
            guard let first = fragment.unicodeScalars.first else { return }
            // Mark only equations emitted by the importer. A closing dollar
            // followed by a digit would otherwise be ambiguous with a price.
            if self.endsInInlineTeX, text.last == "$", CharacterSet.decimalDigits.contains(first) {
                text.append(" ")
            }
            text += fragment
            self.endsInInlineTeX = endsInInlineTeX
                || (self.endsInInlineTeX && fragment.allSatisfy(\.isWhitespace))
        }
    }

    private static func renderChildren(
        of node: Node, into out: inout MarkdownOutput, preserveWhitespace: Bool = false, inList: Bool = false,
        depth: Int = 0, ocrProjection: Bool = false, inTableCell: Bool = false
    ) {
        for child in node.getChildNodes() {
            render(child, into: &out, preserveWhitespace: preserveWhitespace, inList: inList,
                   depth: depth + 1, ocrProjection: ocrProjection, inTableCell: inTableCell)
        }
    }

    /// Renders inline Markdown with prose whitespace collapsed and literal
    /// code and TeX preserved.
    private static func inlineContent(
        _ element: Element, inList: Bool, depth: Int, ocrProjection: Bool, inTableCell: Bool
    ) -> MarkdownOutput {
        var out = MarkdownOutput()
        renderChildren(of: element, into: &out, inList: inList, depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
        out.text = consumeListBoundaries(out.text, flattenInline: true).trimmingCharacters(in: .whitespaces)
        return out
    }

    /// Flattened contexts cannot carry block metadata. Literal source text is
    /// already escaped; semantic code must retain a marker-looking literal.
    private static func consumeListBoundaries(_ markdown: String, flattenInline: Bool = false) -> String {
        MarkdownTableCell.mapCodeSpans(markdown, code: { $0 }, math: { span in
            guard flattenInline, span.contains(where: \.isNewline) else { return span }
            // Only display spans can contain newlines. Remove TeX comments
            // before unfolding so their scope stays on the original line.
            let tex = unfoldInlineTeX(String(span.dropFirst(2).dropLast(2)))
            return tex.isEmpty ? "" : "$$" + tex + "$$"
        }, plain: { plain in
            let text = plain.replacingOccurrences(of: MarkdownLiteral.listRestartBoundary, with: "")
            return flattenInline ? collapseWhitespace(text) : text
        })
    }

    private static func render(
        _ node: Node, into out: inout MarkdownOutput, preserveWhitespace: Bool = false, inList: Bool = false,
        depth: Int = 0, ocrProjection: Bool = false, inTableCell: Bool = false
    ) {
        // Bound semantic recursion while retaining all visible text from an
        // unusually deep subtree. The fallback traversal itself is iterative.
        guard depth < 64 else {
            let text = flattenedText(node)
            out.append(preserveWhitespace ? text : escapeLiteral(collapseWhitespace(text), blockSyntax: inList))
            return
        }
        if let text = node as? TextNode {
            let whole = text.getWholeText()
            // Canonical Markdown must distinguish literal source characters
            // from markup emitted by semantic HTML tags.
            out.append(preserveWhitespace ? whole : escapeLiteral(collapseWhitespace(whole), blockSyntax: inList))
            return
        }
        guard let element = node as? Element else { return }

        let tag = element.tagName().lowercased()
        if ocrProjection {
            // OCR supplies only the safe DOM generated by our Markdown renderer.
            if let tex = projectedTeX(element) {
                out.append(tex, endsInInlineTeX: !tex.hasPrefix("$$"))
                return
            }
            if tag == "sup", element.hasClass("footnote-ref"),
               let link = element.children().first(), link.tagName().lowercased() == "a",
               let target = try? link.attr("href"), target.hasPrefix("#"),
               let marker = footnoteMarker(String(target.dropFirst())) {
                out.append(marker)
                return
            }
            if tag == "section", element.hasClass("footnotes"),
               let items = element.children().array().first(where: { $0.tagName().lowercased() == "ol" }) {
                out.append("\n\n" + footnoteDefinitions(items, depth: depth) + "\n\n")
                return
            }
        }

        switch tag {
        case "script", "style", "noscript", "head", "title", "meta", "link", "svg":
            return // non-content

        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(element.tagName().dropFirst()) ?? 1
            let text = inlineContent(element, inList: inList, depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell).text
            if !text.isEmpty { out.append("\n\n\(String(repeating: "#", count: level)) \(text)\n\n") }

        case "br":
            out.append("  \n")

        case "hr":
            out.append("\n\n---\n\n")

        case "strong", "b":
            let t = inlineContent(element, inList: inList, depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell).text
            if !t.isEmpty { out.append("**\(t)**") }

        case "em", "i":
            let t = inlineContent(element, inList: inList, depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell).text
            if !t.isEmpty { out.append("*\(t)*") }

        case "code":
            if element.parent()?.tagName().lowercased() == "pre" {
                // The enclosing pre element supplies the code markup.
                renderChildren(of: element, into: &out, preserveWhitespace: true, inList: inList,
                               depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
            } else {
                let literal = (try? element.text(trimAndNormaliseWhitespace: false)) ?? ""
                out.append(inlineCode(literal))
            }

        case "pre":
            var content = MarkdownOutput()
            renderChildren(of: element, into: &content, preserveWhitespace: true, inList: inList,
                           depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
            if inTableCell {
                // Pipe tables require one line per row.
                if !content.text.isEmpty { out.append("\n\n" + inlineCode(content.text) + "\n\n") }
            } else {
                let fence = MarkdownLiteral.codeFence(content.text, minimum: 3, checkCancellation: {})
                out.append("\n\n\(fence)\n\(content.text)\n\(fence)\n\n")
            }

        case "a":
            let label = inlineContent(element, inList: inList, depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
            let href = canonicalDestination(resolvedURL(element, attribute: "href"))
            if href.isEmpty {
                out.append(label.text, endsInInlineTeX: label.endsInInlineTeX)
            } else if !label.text.isEmpty {
                out.append("[\(label.text)](\(href))")
            }

        case "img":
            let source = imageSource(element)
            guard !source.isEmpty else { return }
            let alt = escapeLiteral((try? element.attr("alt")) ?? "", blockSyntax: false)
            let src = canonicalDestination(resolvedMediaSource(source, in: element))
            out.append("![\(alt)](\(src))")

        case "math", "mjx-container":
            guard let math = accessibleMath(element) else {
                renderChildren(of: element, into: &out, preserveWhitespace: preserveWhitespace, inList: inList,
                               depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
                return
            }
            let content = mathContent(math)
            guard !content.text.isEmpty else { return }
            let display = [element, math, math.parent()].compactMap { $0 }.contains {
                let value = ((try? $0.attr("display")) ?? "").lowercased()
                return value == "block" || value == "true"
            }
            let delimiter = display ? "$$" : "$"
            let text = content.isTeX && (!display || inTableCell) ? unfoldInlineTeX(content.text) : content.text
            guard !text.isEmpty else { return }
            // A synthesized delimiter must survive a comment on the last line.
            let close = content.isTeX && display && texEndsInComment(text) ? "\n" + delimiter : delimiter
            let formula = content.isTeX
                ? delimiter + text + close
                : escapeLiteral(text, blockSyntax: inList)
            out.append(display ? "\n\n\(formula)\n\n" : formula,
                       endsInInlineTeX: content.isTeX && !display && !preserveWhitespace)

        case "ul", "ol":
            let list = renderList(element, ordered: tag == "ol", depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
            guard !list.isEmpty else { return }
            // Each semantic element starts a distinct list, including lists in
            // transparent containers or adjacent child lists inside one item.
            // Emit the signal without rescanning accumulated output per list.
            // Normalization drops it at the beginning of a new block scope.
            out.append("\n\n" + MarkdownLiteral.listRestartBoundary + "\n\n" + list + "\n\n")

        case "blockquote":
            var inner = MarkdownOutput()
            renderChildren(of: element, into: &inner, preserveWhitespace: preserveWhitespace, inList: inList,
                           depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
            let quoted = normalizeBlankLines(consumeListBoundaries(inner.text))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
                .map { $0.isEmpty ? ">" : "> \($0)" }
                .joined(separator: "\n")
            if !quoted.isEmpty { out.append("\n\n\(quoted)\n\n") }

        case "table":
            let table = renderTable(element, inList: inList, depth: depth, ocrProjection: ocrProjection)
            if !table.isEmpty { out.append("\n\n\(table)\n\n") }

        case "p" where ocrProjection:
            var paragraph = MarkdownOutput()
            renderChildren(of: element, into: &paragraph, inList: inList, depth: depth, ocrProjection: true, inTableCell: inTableCell)
            if paragraph.text.hasPrefix("$$"), let child = element.children().first(),
               projectedTeX(child) == paragraph.text {
                // The whole paragraph is display TeX. Its lines are not prose markers.
                out.append("\n\n" + paragraph.text + "\n\n")
                return
            }
            let lines = paragraph.text.components(separatedBy: "\n").map { line in
                // Only generated inline code can start with an unescaped tick
                // in these paragraphs. Actual code blocks use the pre path.
                let content = line.drop { $0 == " " || $0 == "\t" }
                return content.hasPrefix("`") ? line : MarkdownLiteral.escapeBlockStart(line)
            }
            out.append("\n\n" + lines.joined(separator: "\n") + "\n\n")

        case "p", "div", "section", "article", "main", "header", "footer", "figure", "figcaption":
            out.append("\n\n")
            renderChildren(of: element, into: &out, preserveWhitespace: preserveWhitespace, inList: inList,
                           depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
            out.append("\n\n")

        default:
            renderChildren(of: element, into: &out, preserveWhitespace: preserveWhitespace, inList: inList,
                           depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
        }
    }

    private static func inlineCode(_ literal: String) -> String {
        guard !literal.isEmpty else { return "" }
        // Fold each line ending before choosing CommonMark padding.
        let code = MarkdownBlockParser.normalizedLineEndings(literal).replacingOccurrences(of: "\n", with: " ")
        return MarkdownLiteral.inlineCode(code)
    }

    private static func projectedTeX(_ element: Element) -> String? {
        guard element.tagName() == "span", element.hasAttr(DocumentRenderer.ocrTeXAttribute) else { return nil }
        return try? element.text(trimAndNormaliseWhitespace: false)
    }

    private static func footnoteMarker(_ target: String) -> String? {
        guard target.hasPrefix("fn-") else { return nil }
        let id = String(target.dropFirst(3))
        guard !id.isEmpty, id.rangeOfCharacter(from: .newlines) == nil else { return nil }
        return "[^\(MarkdownLiteral.escapePunctuation(id, characters: #"\[]<>&"#))]"
    }

    private static func footnoteDefinitions(_ list: Element, depth: Int) -> String {
        list.children().array().compactMap { item in
            guard item.tagName().lowercased() == "li", let target = try? item.attr("id"),
                  let marker = footnoteMarker(target) else { return nil }
            var note = MarkdownOutput()
            renderChildren(of: item, into: &note, depth: depth + 1, ocrProjection: true)
            let text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return marker + ": " + text.replacingOccurrences(of: "\n", with: "\n    ")
        }.joined(separator: "\n")
    }

    private static func flattenedText(_ root: Node) -> String {
        // Enter/exit events preserve separation on both sides of block elements
        // without recursively walking an adversarially deep tree.
        let boundaries: Set<String> = ["address", "article", "aside", "blockquote", "br", "caption", "dd", "details", "dialog", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr", "legend", "li", "main", "menu", "nav", "ol", "p", "pre", "section", "summary", "table", "tbody", "td", "tfoot", "th", "thead", "tr", "ul"]
        var pending: [(Node, Bool)] = [(root, false)], output = ""
        while let (node, exiting) = pending.popLast() {
            if exiting { output += " "; continue }
            if let text = node as? TextNode { output += text.getWholeText(); continue }
            if let element = node as? Element {
                let tag = element.tagName().lowercased()
                if ["script", "style", "noscript", "head", "title", "meta", "link", "svg"].contains(tag) { continue }
                if let math = accessibleMath(element) {
                    output += mathContent(math).text
                    continue
                }
                if boundaries.contains(tag) { output += " "; pending.append((node, true)) }
                if tag == "img" { output += (try? element.attr("alt")) ?? "" }
            }
            pending.append(contentsOf: node.getChildNodes().reversed().map { ($0, false) })
        }
        return output
    }

    /// MathJax renders a visual copy and keeps the original MathML for assistive
    /// technology. Use just the latter when both are present.
    private static func accessibleMath(_ element: Element) -> Element? {
        switch element.tagName().lowercased() {
        case "math": return element
        case "mjx-container": return try? element.select("mjx-assistive-mml math").first()
        default: return nil
        }
    }

    /// Fold physical lines without inserting a space at a TeX comment.
    /// A control word already tokenized before the comment needs a separator
    /// if the first character on the next line could extend its name.
    private static func unfoldInlineTeX(_ tex: String) -> String {
        guard tex.unicodeScalars.contains("%") || tex.rangeOfCharacter(from: .newlines) != nil else { return tex }
        var output = ""
        var needsSpace = false
        var endsInControlWord = false
        for line in tex.components(separatedBy: .newlines) {
            let beforeComment = texBeforeComment(line)
            let fragment = beforeComment.trimmingCharacters(in: .whitespaces)
            let scalars = fragment.unicodeScalars
            guard let first = scalars.first else { continue }
            if needsSpace || (endsInControlWord && MarkdownTableCell.isTeXControlLetter(first)) {
                output.append(" ")
            }
            output += fragment
            needsSpace = beforeComment.endIndex == line.endIndex || beforeComment.last?.isWhitespace == true
            endsInControlWord = !needsSpace && MarkdownTableCell.followsTeXControlWord(
                scalars.endIndex, from: scalars.startIndex, in: scalars
            )
        }
        return output
    }

    private static func texBeforeComment(_ line: String) -> Substring {
        let scalars = line.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "%" { return line[..<index] }
            let next = scalars.index(after: index)
            if scalar == "\\", next < scalars.endIndex {
                if let delimiter = TeXVerbatim.openingDelimiter(at: index, in: scalars) {
                    let body = scalars.index(after: delimiter)
                    // Following a complete token consumes its whole body. Stop
                    // after the first unfinished token to avoid rescanning it.
                    guard let end = scalars[body...].firstIndex(of: scalars[delimiter]) else { return line[...] }
                    index = scalars.index(after: end)
                    continue
                }
                index = scalars.index(after: next)
            } else {
                index = next
            }
        }
        return line[...]
    }

    private static func texEndsInComment(_ tex: String) -> Bool {
        guard tex.contains("%") else { return false }
        let start = tex.lastIndex(where: \.isNewline).map { tex.index(after: $0) } ?? tex.startIndex
        let line = String(tex[start...])
        return texBeforeComment(line).endIndex != line.endIndex
    }

    private static func mathContent(_ math: Element) -> (text: String, isTeX: Bool) {
        // A nested semantics element may annotate just one subexpression.
        let children = math.children().array()
        let annotation = children.count == 1 && children[0].tagName() == "semantics"
            ? children[0].children().first {
                $0.tagName() == "annotation" && (try? $0.attr("encoding")) == "application/x-tex"
            }
            : nil
        let annotatedTeX = try? annotation?.text(trimAndNormaliseWhitespace: false)
        for alternative in [annotatedTeX ?? "", (try? math.attr("alttext")) ?? ""] {
            let tex = alternative.trimmingCharacters(in: .whitespacesAndNewlines)
            if !tex.isEmpty { return (tex, true) }
        }

        // Gather presentation tokens in order, without duplicate semantic
        // annotations or the original HTML's indentation.
        var pending = Array(math.getChildNodes().reversed())
        var text = ""
        while let node = pending.popLast() {
            if let literal = node as? TextNode { text += literal.getWholeText() }
            if let element = node as? Element {
                guard !["annotation", "annotation-xml", "script", "style"].contains(element.tagName()) else { continue }
                pending.append(contentsOf: element.getChildNodes().reversed())
            }
        }
        return (collapseWhitespace(text).trimmingCharacters(in: .whitespacesAndNewlines), false)
    }

    private static func canonicalDestination(_ url: String) -> String {
        let escaped = url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
        return escaped.contains(where: { $0.isWhitespace || $0 == "(" || $0 == ")" }) ? "<\(escaped)>" : escaped
    }

    private static func escapeLiteral(_ text: String, blockSyntax: Bool) -> String {
        let punctuation = blockSyntax ? #"\`*_{}[]<>()#+-.!|"# : #"\`*_{}[]<>"#
        return MarkdownLiteral.escapePunctuation(text, characters: punctuation + "$")
    }

    /// Cell content already carries canonical inline escapes. Add only missing
    /// pipe escapes; doubling existing backslashes would create visible slashes.
    private static func escapeTablePipes(_ text: String) -> String {
        var output = "", escaped = false
        for character in text.unicodeScalars {
            if character == "|", !escaped { output.append("\\") }
            output.unicodeScalars.append(character)
            escaped = character == "\\" && !escaped
        }
        return output
    }

    /// Resolves an element attribute to an absolute URL (against the parse base
    /// URI), falling back to the raw attribute value when there's no base.
    private static func resolvedURL(_ element: Element, attribute: String) -> String {
        if let absolute = try? element.absUrl(attribute), !absolute.isEmpty {
            return absolute
        }
        return (try? element.attr(attribute)) ?? ""
    }

    static func resolvedMediaSource(_ source: String, in element: Element) -> String {
        let absolute = StringUtil.resolve(element.getBaseUri(), relUrl: source)
        return absolute.isEmpty ? source : absolute
    }

    /// Selects the image candidate for both the article scorer and the renderer.
    static func imageSource(_ element: Element) -> String {
        func attribute(_ name: String) -> String {
            ((try? element.attr(name)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let src = attribute("src")
        guard src.isEmpty || isSmallRasterPlaceholder(src) else { return src }
        for name in ["data-src", "data-original", "data-lazy-src"] {
            let candidate = attribute(name)
            if !candidate.isEmpty { return candidate }
        }
        for name in ["data-srcset", "srcset"] {
            // The first URL ends at whitespace, with trailing commas removed.
            // Commas within the URL are valid, including those in data URLs.
            let token = attribute(name).drop { $0.isWhitespace || $0 == "," }.prefix { !$0.isWhitespace }
            let candidate = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ","))
            if !candidate.isEmpty { return candidate }
        }
        return src
    }

    private static func isSmallRasterPlaceholder(_ source: String) -> Bool {
        guard source.prefix(11).lowercased() == "data:image/", let separator = source.firstIndex(of: ",") else {
            return false
        }
        let metadata = source[..<separator].lowercased()
        // Use Readability's 100-byte heuristic for raster images. Small SVGs
        // can be meaningful, and a raster source is kept if there is no fallback.
        return metadata.hasSuffix(";base64") && !metadata.hasPrefix("data:image/svg+xml")
            && source[source.index(after: separator)...].utf8.count < 133
    }

    private static func renderList(
        _ element: Element, ordered: Bool, depth: Int, ocrProjection: Bool, inTableCell: Bool
    ) -> String {
        func ordinal(_ node: Element, attribute: String) -> Int? {
            guard let raw = try? node.attr(attribute),
                  let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  (0...999_999_999).contains(value) else { return nil }
            return value
        }

        var lines: [String] = []
        var index = ordered ? ordinal(element, attribute: "start") ?? 1 : 1
        for child in element.children().array() where child.tagName().lowercased() == "li" {
            var itemBody = MarkdownOutput()
            renderChildren(of: child, into: &itemBody, inList: true, depth: depth, ocrProjection: ocrProjection, inTableCell: inTableCell)
            let text = normalizeBlankLines(itemBody.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if ordered, let value = ordinal(child, attribute: "value") { index = value }
            let marker = ordered ? "\(index). " : "- "
            let indent = String(repeating: " ", count: marker.count)
            let rendered = text.components(separatedBy: "\n").enumerated().map { offset, line in
                offset == 0 ? "\(marker)\(line)" : "\(indent)\(line)"
            }.joined(separator: "\n")
            lines.append(rendered)
            if index < 999_999_999 { index += 1 }
        }
        return lines.joined(separator: "\n")
    }

    private static func renderTable(_ element: Element, inList: Bool, depth: Int, ocrProjection: Bool) -> String {
        var rows: [[String]] = []
        let trs = (try? element.select("tr"))?.array() ?? []
        for tr in trs {
            let cells = tr.children().array().filter { ["td", "th"].contains($0.tagName().lowercased()) }
            guard !cells.isEmpty else { continue }
            rows.append(cells.map { cell in
                // Flatten the inline markup before adding table-specific pipe escapes.
                MarkdownTableCell.escapeCanonicalDelimiters(
                    inlineContent(cell, inList: inList, depth: depth, ocrProjection: ocrProjection, inTableCell: true).text
                )
            })
        }
        guard !rows.isEmpty else { return "" }
        let columns = rows.map(\.count).max() ?? 0
        func pad(_ row: [String]) -> [String] { row + Array(repeating: "", count: max(0, columns - row.count)) }
        var md = "| " + pad(rows[0]).joined(separator: " | ") + " |\n"
        md += "| " + Array(repeating: "---", count: columns).joined(separator: " | ") + " |"
        for row in rows.dropFirst() {
            md += "\n| " + pad(row).joined(separator: " | ") + " |"
        }
        return md
    }

    // MARK: - Whitespace

    /// Collapses runs of whitespace (including newlines) to a single space, for
    /// inline text where HTML treats all whitespace as equivalent.
    private static func collapseWhitespace(_ s: String) -> String {
        s.replacingOccurrences(of: "[ \\t\\r\\n\\f]+", with: " ", options: .regularExpression)
    }

    /// Collapses consecutive paragraph breaks outside literal Markdown code.
    private static func normalizeBlankLines(_ s: String) -> String {
        var output = MarkdownTableCell.mapCodeSpans(s, code: { $0 }, math: { $0 }, plain: {
            $0.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        })
        if let start = output.firstIndex(where: { !$0.isWhitespace }), output[start...].hasPrefix(MarkdownLiteral.listRestartBoundary) {
            let end = output.index(start, offsetBy: MarkdownLiteral.listRestartBoundary.count)
            output.removeSubrange(start..<end)
        }
        return output
    }
}
