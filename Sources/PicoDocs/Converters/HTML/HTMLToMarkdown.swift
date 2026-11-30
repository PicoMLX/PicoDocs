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
    static func convert(element: Element) -> String {
        var out = MarkdownOutput()
        render(element, into: &out)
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

    private static func renderChildren(of node: Node, into out: inout MarkdownOutput, preserveWhitespace: Bool = false, inList: Bool = false, depth: Int = 0) {
        for child in node.getChildNodes() {
            render(child, into: &out, preserveWhitespace: preserveWhitespace, inList: inList, depth: depth + 1)
        }
    }

    /// Renders an element's children to a trimmed inline string (whitespace
    /// collapsed — used for headings, links, emphasis, etc.).
    private static func inlineContent(_ element: Element, inList: Bool, depth: Int) -> MarkdownOutput {
        var out = MarkdownOutput()
        renderChildren(of: element, into: &out, inList: inList, depth: depth)
        out.text = collapseWhitespace(consumeListBoundaries(out.text)).trimmingCharacters(in: .whitespaces)
        return out
    }

    /// Flattened contexts cannot carry block metadata. Literal source text is
    /// already escaped; semantic code must retain a marker-looking literal.
    private static func consumeListBoundaries(_ markdown: String) -> String {
        MarkdownTableCell.mapCodeSpans(markdown, code: { $0 }, plain: {
            $0.replacingOccurrences(of: MarkdownLiteral.listRestartBoundary, with: "")
        })
    }

    private static func render(_ node: Node, into out: inout MarkdownOutput, preserveWhitespace: Bool = false, inList: Bool = false, depth: Int = 0) {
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

        switch element.tagName().lowercased() {
        case "script", "style", "noscript", "head", "title", "meta", "link", "svg":
            return // non-content

        case "h1", "h2", "h3", "h4", "h5", "h6":
            let level = Int(element.tagName().dropFirst()) ?? 1
            let text = inlineContent(element, inList: inList, depth: depth).text
            if !text.isEmpty { out.append("\n\n\(String(repeating: "#", count: level)) \(text)\n\n") }

        case "br":
            out.append("  \n")

        case "hr":
            out.append("\n\n---\n\n")

        case "strong", "b":
            let t = inlineContent(element, inList: inList, depth: depth).text
            if !t.isEmpty { out.append("**\(t)**") }

        case "em", "i":
            let t = inlineContent(element, inList: inList, depth: depth).text
            if !t.isEmpty { out.append("*\(t)*") }

        case "code":
            if element.parent()?.tagName().lowercased() == "pre" {
                renderChildren(of: element, into: &out, preserveWhitespace: true, inList: inList, depth: depth) // inside a fenced block
            } else {
                let t = (try? element.text()) ?? ""
                if !t.isEmpty { out.append("`\(t)`") }
            }

        case "pre":
            out.append("\n\n```\n")
            renderChildren(of: element, into: &out, preserveWhitespace: true, inList: inList, depth: depth)
            out.append("\n```\n\n")

        case "a":
            let label = inlineContent(element, inList: inList, depth: depth)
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
            let absolute = StringUtil.resolve(element.getBaseUri(), relUrl: source)
            let src = canonicalDestination(absolute.isEmpty ? source : absolute)
            out.append("![\(alt)](\(src))")

        case "math", "mjx-container":
            guard let math = accessibleMath(element) else {
                renderChildren(of: element, into: &out, preserveWhitespace: preserveWhitespace, inList: inList, depth: depth)
                return
            }
            let content = mathContent(math)
            guard !content.text.isEmpty else { return }
            let display = [element, math, math.parent()].compactMap { $0 }.contains {
                let value = ((try? $0.attr("display")) ?? "").lowercased()
                return value == "block" || value == "true"
            }
            let delimiter = display ? "$$" : "$"
            let text = content.isTeX && !display ? unfoldInlineTeX(content.text) : content.text
            guard !text.isEmpty else { return }
            let formula = content.isTeX
                ? delimiter + text + delimiter
                : escapeLiteral(text, blockSyntax: inList)
            out.append(display ? "\n\n\(formula)\n\n" : formula,
                       endsInInlineTeX: content.isTeX && !display && !preserveWhitespace)

        case "ul", "ol":
            let list = renderList(element, ordered: element.tagName().lowercased() == "ol", depth: depth)
            guard !list.isEmpty else { return }
            // Each semantic element starts a distinct list, including lists in
            // transparent containers or adjacent child lists inside one item.
            // Emit the signal without rescanning accumulated output per list.
            // Normalization drops it at the beginning of a new block scope.
            out.append("\n\n" + MarkdownLiteral.listRestartBoundary + "\n\n" + list + "\n\n")

        case "blockquote":
            var inner = MarkdownOutput()
            renderChildren(of: element, into: &inner, preserveWhitespace: preserveWhitespace, inList: inList, depth: depth)
            let quoted = normalizeBlankLines(consumeListBoundaries(inner.text))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
                .map { $0.isEmpty ? ">" : "> \($0)" }
                .joined(separator: "\n")
            if !quoted.isEmpty { out.append("\n\n\(quoted)\n\n") }

        case "table":
            let table = renderTable(element, inList: inList, depth: depth)
            if !table.isEmpty { out.append("\n\n\(table)\n\n") }

        case "p", "div", "section", "article", "main", "header", "footer", "figure", "figcaption":
            out.append("\n\n")
            renderChildren(of: element, into: &out, preserveWhitespace: preserveWhitespace, inList: inList, depth: depth)
            out.append("\n\n")

        default:
            renderChildren(of: element, into: &out, preserveWhitespace: preserveWhitespace, inList: inList, depth: depth)
        }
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

    /// Single-dollar spans have one logical line. Remove source indentation
    /// around wraps while retaining TeX escapes and spacing within each line.
    private static func unfoldInlineTeX(_ tex: String) -> String {
        guard tex.unicodeScalars.contains("%") || tex.rangeOfCharacter(from: .newlines) != nil else { return tex }
        return tex.components(separatedBy: .newlines)
            .map { texBeforeComment($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func texBeforeComment(_ line: String) -> Substring {
        let scalars = line.unicodeScalars
        let verb = #"\verb"#.unicodeScalars
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            if scalar == "%" { return line[..<index] }
            let next = scalars.index(after: index)
            if scalar == "\\", next < scalars.endIndex {
                if scalars[index...].starts(with: verb) {
                    var delimiter = scalars.index(index, offsetBy: verb.count)
                    if delimiter < scalars.endIndex, scalars[delimiter] == "*" {
                        delimiter = scalars.index(after: delimiter)
                    }
                    if delimiter < scalars.endIndex {
                        let marker = scalars[delimiter]
                        if !marker.properties.isAlphabetic, !marker.properties.isWhitespace {
                            let body = scalars.index(after: delimiter)
                            // A verbatim token consumes its delimiter pair.
                            // An unfinished token cannot be rescanned at every slash in the suffix.
                            guard let end = scalars[body...].firstIndex(of: marker) else { return line[...] }
                            index = scalars.index(after: end)
                            continue
                        }
                    }
                }
                index = scalars.index(after: next)
            } else {
                index = next
            }
        }
        return line[...]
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

    private static func renderList(_ element: Element, ordered: Bool, depth: Int) -> String {
        var lines: [String] = []
        var index = 1
        for child in element.children().array() where child.tagName().lowercased() == "li" {
            var itemBody = MarkdownOutput()
            renderChildren(of: child, into: &itemBody, inList: true, depth: depth)
            let text = normalizeBlankLines(itemBody.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let marker = ordered ? "\(index). " : "- "
            let indent = String(repeating: " ", count: marker.count)
            let rendered = text.components(separatedBy: "\n").enumerated().map { offset, line in
                offset == 0 ? "\(marker)\(line)" : "\(indent)\(line)"
            }.joined(separator: "\n")
            lines.append(rendered)
            index += 1
        }
        return lines.joined(separator: "\n")
    }

    private static func renderTable(_ element: Element, inList: Bool, depth: Int) -> String {
        var rows: [[String]] = []
        let trs = (try? element.select("tr"))?.array() ?? []
        for tr in trs {
            let cells = tr.children().array().filter { ["td", "th"].contains($0.tagName().lowercased()) }
            guard !cells.isEmpty else { continue }
            rows.append(cells.map { cell in
                // Render the cell's children through the walker so inline links /
                // images / emphasis survive; collapse to a single line (table
                // cells can't contain newlines) and escape pipes.
                var output = MarkdownOutput()
                renderChildren(of: cell, into: &output, inList: inList, depth: depth)
                // A table cell flattens block structure to inline text. Consume
                // generated list metadata before that marker can become visible.
                let rendered = consumeListBoundaries(output.text)
                return MarkdownTableCell.escapeCanonicalDelimiters(
                    collapseWhitespace(rendered).trimmingCharacters(in: .whitespaces)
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

    /// Collapses 3+ consecutive newlines down to a paragraph break.
    private static func normalizeBlankLines(_ s: String) -> String {
        var output = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        if let start = output.firstIndex(where: { !$0.isWhitespace }), output[start...].hasPrefix(MarkdownLiteral.listRestartBoundary) {
            let end = output.index(start, offsetBy: MarkdownLiteral.listRestartBoundary.count)
            output.removeSubrange(start..<end)
        }
        return output
    }
}
