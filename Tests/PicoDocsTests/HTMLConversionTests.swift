//
//  HTMLConversionTests.swift
//  PicoDocsTests
//
//  HTML → Markdown (issue #2: HTML used to come back as raw markup) plus the
//  pure-Swift Readability extraction pass. Readability is exercised through the
//  engine so the integrated path (detect → convert → render) is covered.
//

import Foundation
import SwiftSoup
import Testing
import ZIPFoundation
@testable import PicoDocs

@Suite("HTML to Markdown")
struct HTMLConversionTests {

    /// Convert an HTML string with Readability off, so the full body is rendered
    /// deterministically (the structural assertions don't depend on scoring).
    private func fullBodyMarkdown(_ html: String, url: URL? = nil) async throws -> String {
        try await PicoDocsEngine.convert(
            data: Data(html.utf8),
            filename: "page.html",
            mimeType: "text/html",
            url: url,
            enhanceReadability: false
        ).markdown()
    }

    @Test func preformattedTableCellsKeepRowsAndFollowingContent() async throws {
        let html = """
        <p>Before the table.</p>
        <table>
          <tr><th>Kind</th><th>Value</th></tr>
          <tr><td>Multiline</td><td><div><pre><code>  left | right
         next  row  </code></pre></div></td></tr>
          <tr><td>Inline</td><td><code> keep  me </code></td></tr>
          <tr><td>Empty</td><td><pre><code></code></pre></td></tr>
          <tr><td>Final</td><td>still here</td></tr>
        </table>
        <p>Following content.</p>
        <pre><code>outside
          indent</code></pre>
        """
        let result = try await PicoDocsEngine.convert(data: Data(html.utf8), filename: "cells.html", enhanceReadability: false)
        let table = #"""
        | Kind | Value |
        | --- | --- |
        | Multiline | `   left \| right  next  row   ` |
        | Inline | `  keep  me  ` |
        | Empty |  |
        | Final | still here |
        """#
        let markdown = result.markdown()
        #expect(markdown.contains(table))
        #expect(markdown.contains("Following content."))
        #expect(markdown.contains("```\noutside\n  indent\n```"))

        let rendered = try DocumentRenderer.render(result, to: .html)
        #expect(rendered.contains("<td>Multiline</td><td><code>  left | right  next  row  </code></td>"))
        #expect(rendered.contains("<td>Inline</td><td><code> keep  me </code></td>"))
        #expect(rendered.contains("<td>Empty</td><td></td>"))
        #expect(rendered.contains("<td>Final</td><td>still here</td>"))
        #expect(rendered.contains("<p>Following content.</p>"))
        #expect(rendered.contains("<pre><code>outside\n  indent</code></pre>"))
    }

    @Test("Headings and emphasis become Markdown")
    func headingsAndEmphasis() async throws {
        let md = try await fullBodyMarkdown(
            "<html><body><h1>Title</h1><p>Hello <strong>world</strong> and <em>more</em>.</p></body></html>"
        )
        #expect(md.contains("# Title"))
        #expect(md.contains("**world**"))
        #expect(md.contains("*more*"))
    }

    @Test("HTML is not returned as raw markup")
    func noRawMarkup() async throws {
        let md = try await fullBodyMarkdown("<html><body><p>Just text</p></body></html>")
        #expect(md.contains("Just text"))
        #expect(!md.contains("<p>"))
        #expect(!md.contains("</p>"))
    }

    @Test("Relative links resolve against the document URL")
    func relativeLinks() async throws {
        let md = try await PicoDocsEngine.convert(
            data: Data("<html><body><p><a href=\"/about\">About</a></p></body></html>".utf8),
            url: try #require(URL(string: "https://example.com/index.html")),
            enhanceReadability: false
        ).markdown()
        #expect(md.contains("[About](https://example.com/about)"))
    }

    @Test("Lazy image sources preserve real src values and use the first responsive candidate")
    func lazyImageSources() async throws {
        let markdown = try await fullBodyMarkdown("""
        <html><body>
        <img alt="Replacement" src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7"
            data-src="images/real.jpg" data-original="unused.jpg">
        <img alt="Original attribute" src="  " data-original="original.png" data-lazy-src="unused.png">
        <img alt="Lazy attribute" data-lazy-src="deferred.jpg" data-srcset="unused.jpg 1x">
        <img alt="Responsive" data-srcset="tiny(1).jpg 1x, large.jpg 2x" srcset="unused.jpg 1x">
        <img alt="SVG candidate" srcset="data:image/svg+xml,%3Csvg%2F%3E 1x, other.svg 2x">
        <img alt="Primary source" src="primary.jpg" data-src="unused.jpg">
        <img alt="Embedded SVG" src="data:image/svg+xml;base64,PHN2Zy8+" data-src="unused.svg">
        </body></html>
        """, url: try #require(URL(string: "https://example.com/section/page.html")))
        #expect(markdown.contains("![Replacement](https://example.com/section/images/real.jpg)"))
        #expect(markdown.contains("![Original attribute](https://example.com/section/original.png)"))
        #expect(markdown.contains("![Lazy attribute](https://example.com/section/deferred.jpg)"))
        #expect(markdown.contains("![Responsive](<https://example.com/section/tiny(1).jpg>)"))
        #expect(markdown.contains("![SVG candidate](data:image/svg+xml,%3Csvg%2F%3E)"))
        #expect(markdown.contains("![Primary source](https://example.com/section/primary.jpg)"))
        #expect(markdown.contains("![Embedded SVG](data:image/svg+xml;base64,PHN2Zy8+)"))
    }

    @Test("MathML prefers TeX, keeps presentation text, and skips MathJax's visual copy")
    func mathMLAlternatives() async throws {
        let markdown = try await fullBodyMarkdown(#"""
        <html><body>
        <p>Answer <math alttext="x^2"><mtext>fallback</mtext></math>.</p>
        <mjx-container display="true">
          <mjx-math aria-hidden="true"><mtext>visual copy</mtext></mjx-math>
          <mjx-assistive-mml>
            <math alttext="secondary"><semantics>
              <mtext>fallback</mtext><annotation encoding="application/x-tex">\frac{1}{2}</annotation>
            </semantics></math>
          </mjx-assistive-mml>
        </mjx-container>
        <p><math><semantics><mrow><mi>a</mi><mo>≤</mo><mn>2</mn></mrow><annotation>semantics copy</annotation></semantics></math></p>
        <p><math><mrow><semantics><mi>x</mi><annotation encoding="application/x-tex">x</annotation></semantics><mo>+</mo><mi>y</mi></mrow></math></p>
        </body></html>
        """#)
        #expect(markdown.contains("Answer $x^2$."))
        #expect(markdown.components(separatedBy: #"$$\frac{1}{2}$$"#).count - 1 == 1)
        #expect(markdown.components(separatedBy: "a≤2").count - 1 == 1)
        #expect(!markdown.contains("fallback"))
        #expect(!markdown.contains("secondary"))
        #expect(!markdown.contains("visual copy"))
        #expect(!markdown.contains("semantics copy"))
        #expect(markdown.hasSuffix("x+y"))
    }

    @Test("TeX syntax remains literal in text, HTML, and Office exports", arguments: [true, false])
    func mathTeXExports(_ enhanceReadability: Bool) async throws {
        let inline = #"$\{x\}$"#
        let conditional = #"$\operatorname{E}[X](\{y\})$"#
        let display = #"$$\begin{matrix} a & b \\ c & d \end{matrix}$$"#
        let source = #"""
        <article>
        <p>A substantial lead paragraph identifies the article for Readability. It keeps enough surrounding prose to
        make the equation part of the selected article and verifies the relationship between inline and display math.</p>
        <p>Inline <math alttext="\{x\}"><mi>x</mi></math> before the matrix.</p>
        <p>Conditional <math><semantics><mi>x</mi><annotation encoding="application/x-tex">\operatorname{E}[X](\{y\})</annotation></semantics></math>.</p>
        <math display="block"><semantics><mi>matrix</mi><annotation encoding="application/x-tex">\begin{matrix} a &amp; b \\ c &amp; d \end{matrix}</annotation></semantics></math>
        </article>
        """#
        let result = try await PicoDocsEngine.convert(
            data: Data(source.utf8), filename: "equations.html", enhanceReadability: enhanceReadability
        )
        let plaintext = try DocumentRenderer.render(result, to: .plaintext)
        let html = try DocumentRenderer.render(result, to: .html)
        for formula in [inline, conditional, display] {
            #expect(result.markdown().contains(formula))
            #expect(plaintext.contains(formula))
            #expect(html.contains(formula.replacingOccurrences(of: "&", with: "&amp;")))
        }
        for (format, path) in [(ExportableFileType.docx, "word/document.xml"), (.pptx, "ppt/slides/slide1.xml")] {
            let data = try PicoDocsEngine.write(result, to: format)
            let archive = try Archive(data: data, accessMode: .read)
            let bytes = try ZIPEntryReader.read(archive, path: path)
            let xml = String(decoding: try #require(bytes), as: UTF8.self)
            #expect(xml.contains(inline))
            #expect(xml.contains(conditional))
            #expect(xml.contains(display.replacingOccurrences(of: "&", with: "&amp;")))
        }
    }

    @Test("Multiline display TeX remains opaque in text, HTML, and native Office", arguments: [true, false])
    func multilineDisplayTeXExports(_ enhanceReadability: Bool) async throws {
        let display = #"""
        $$\begin{aligned}
          \{x\}\% + \verb|%$| &= 1 \\% `comment code` and a fake $$
        \text{cost $5$ % a fake closing brace } and another $$
          ``bonus $2$} + \{z\}
        |x| &= \operatorname{E}[X](\{y\})
        \end{aligned}% last comment $$
        $$
        """#
        let source = """
        <article>
        <p>A substantial lead paragraph identifies the article for Readability and keeps the multiline display equation
        within the selected article, with enough surrounding prose to score as a genuine body of text.</p>
        <math display="block"><semantics><mi>equation</mi><annotation encoding="application/x-tex">\(display.dropFirst(2).dropLast(2).replacingOccurrences(of: "&", with: "&amp;"))</annotation></semantics></math>
        <p>Ordinary <strong>prose</strong> follows.</p>
        </article>
        """
        let result = try await PicoDocsEngine.convert(
            data: Data(source.utf8), filename: "equations.html", enhanceReadability: enhanceReadability
        )
        #expect(result.markdown().contains(display))
        #expect(try DocumentRenderer.render(result, to: .plaintext).contains(display))
        let html = try DocumentRenderer.render(result, to: .html)
        let escapedDisplay = display.replacingOccurrences(of: "&", with: "&amp;")
        #expect(html.contains(escapedDisplay))
        #expect(html.contains("Ordinary <strong>prose</strong> follows."))

        for (format, path, lineBreak) in [
            (ExportableFileType.docx, "word/document.xml", "<w:br/>"),
            (.pptx, "ppt/slides/slide1.xml", "<a:br/>"),
            (.xlsx, "xl/worksheets/sheet1.xml", "</row>"),
        ] {
            let data = try PicoDocsEngine.write(result, to: format)
            let archive = try Archive(data: data, accessMode: .read)
            let extracted = try ZIPEntryReader.read(archive, path: path)
            let bytes = try #require(extracted)
            var xml = String(decoding: bytes, as: UTF8.self)[...]
            for (index, line) in escapedDisplay.components(separatedBy: "\n").enumerated() {
                if index > 0 {
                    let separator = try #require(xml.range(of: lineBreak))
                    xml = xml[separator.upperBound...]
                }
                let position = try #require(xml.range(of: line))
                xml = xml[position.upperBound...]
            }
        }
    }

    @Test("Authored Markdown keeps ordinary percent signs and inline dollar expressions")
    func authoredMarkdownPercentSigns() async throws {
        let formula = #"$\text{50% paid $5$}+\{y\}$"#
        let source = "Use " + formula + " with 20% and `nearby`."
        let result = try await PicoDocsEngine.convert(data: Data(source.utf8), filename: "inline.md")
        #expect(result.markdown() == source)
        #expect(try DocumentRenderer.render(result, to: .plaintext) == "Use " + formula + " with 20% and nearby.")
        #expect(try DocumentRenderer.render(result, to: .html).contains("Use " + formula + " with 20% and <code>nearby</code>."))
    }

    @Test("Rejected display candidates do not retry delimiters inside comments")
    func rejectedDisplayCommentsStayBounded() {
        let comment = String(repeating: "$$x% ", count: 2_048)
        let prefix = "$$x%" + comment + "\n$$1\n\n"
        let source = prefix + "Nearby `code` and $z$"
        let metrics = MarkdownTableCell.ScanMetrics()
        let output = MarkdownTableCell.mapCodeSpans(
            source, keepDelimiters: false, code: { "<code>\($0)</code>" },
            math: { "<math>\($0)</math>" }, scanMetrics: metrics, plain: { $0 }
        )
        #expect(output == prefix + "Nearby <code>code</code> and <math>$z$</math>")
        #expect(MarkdownInlineParser.parse(source).last == .code("$z$"))
        #expect(metrics.mathScalars < source.unicodeScalars.count * 3)
    }

    @Test("Inline TeX drops comments and retains nearby citations", arguments: [true, false])
    func inlineTeXLineWrapping(_ enhanceReadability: Bool) async throws {
        let source = #"""
        <article>
        <p>A substantial introductory paragraph identifies this article for Readability while providing enough prose
        to score the same content with both inline math alternatives throughout the common conversion path.</p>
        <p>Alternate text <math alttext="\{x\}\%% discarded alt note&#10;&#9;+  \{y\}"><mi>visible alt</mi></math><sup><span>2</span></sup> follows.</p>
        <p>Annotation <a><math><semantics><mi>visible annotation</mi><annotation encoding="application/x-tex">\{p\}\\% discarded annotation note
          + \{q\}</annotation></semantics></math> </a>٣ follows.</p>
        <p>Text <math alttext="\text{foo% discarded text note&#10; bar}+\alpha% discarded control note&#10; beta+\text{yes % discarded space note&#10; no}"><mi>visible words</mi></math>.</p>
        </article>
        """#
        let result = try await PicoDocsEngine.convert(
            data: Data(source.utf8), filename: "inline-math.html", enhanceReadability: enhanceReadability
        )
        let markdown = result.markdown()
        let plaintext = try DocumentRenderer.render(result, to: .plaintext)
        let html = try DocumentRenderer.render(result, to: .html)
        let formulas = [
            #"$\{x\}\%+  \{y\}$ 2 follows."#,
            #"$\{p\}\\+ \{q\}$ ٣ follows."#,
            #"$\text{foobar}+\alpha beta+\text{yes no}$."#,
        ]
        #expect(!markdown.contains("discarded"))
        for formula in formulas {
            #expect(markdown.contains(formula))
            #expect(plaintext.contains(formula))
            #expect(html.contains(formula))
        }
        for (format, path, tag) in [(ExportableFileType.docx, "word/document.xml", "w:t"), (.pptx, "ppt/slides/slide1.xml", "a:t")] {
            let data = try PicoDocsEngine.write(result, to: format)
            let archive = try Archive(data: data, accessMode: .read)
            let extracted = try ZIPEntryReader.read(archive, path: path)
            let xml = String(decoding: try #require(extracted), as: UTF8.self)
            let document = try SwiftSoup.parse(xml, "", SwiftSoup.Parser.xmlParser())
            let text = try document.getElementsByTag(tag).array().map { try $0.text(trimAndNormaliseWhitespace: false) }.joined()
            for formula in formulas { #expect(text.contains(formula)) }
        }
    }

    @Test("Display math preserves line breaks alongside fenced code and ordinary Markdown")
    func displayMathRespectsBlockBoundaries() throws {
        let code = #"$$\{literal\}"# + "\n# code$$"
        let formula = #"$$"# + "\n" + #"\{x\}"# + "\n$$"
        let prose = "Ordinary line\nand **bold** text."
        let markdown = "~~~\n" + code + "\n~~~\n\n" + formula + "\n\n" + prose
        #expect(MarkdownBlockParser.parse(markdown) == [.code(code), .paragraph(formula), .paragraph(prose)])

        let result = ConverterResult(sections: [.init(markdown: markdown)])
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("<pre><code>\(code)</code></pre>"))
        #expect(html.contains("<p>\(formula)</p>"))
        #expect(html.contains("<p>Ordinary line<br>\nand <strong>bold</strong> text.</p>"))
    }

    @Test("Display lookahead can repeat a successful line immediately after prose")
    func displayMathLookaheadRepeats() throws {
        let display = #"""
        $$\begin{aligned}
        \{x\}
        |y|
        \end{aligned}$$
        """#
        let source = "Intro\n" + display
        let lines = source.components(separatedBy: "\n")
        var lookahead = MarkdownBlockParser.DisplayMathBlocks(source)
        #expect(lookahead.end(startingAt: 1, lines: lines) == lines.count)
        #expect(lookahead.end(startingAt: 1, lines: lines) == lines.count)
        #expect(MarkdownBlockParser.parse(source) == [.paragraph("Intro"), .paragraph(display)])
        let result = ConverterResult(sections: [.init(markdown: source)])
        #expect(try DocumentRenderer.render(result, to: .html).contains("<p>" + display + "</p>"))
        #expect(try DocumentRenderer.render(result, to: .plaintext) == "Intro\n\n" + display)
    }

    @Test("Leading display math keeps its comment newline inside list items")
    func leadingListDisplayMath() async throws {
        let display = #"$$\{x\}% comment"# + "\n" + #"+\{y\}$$"#
        let authored = "- " + display.replacingOccurrences(of: "\n", with: "\n  ") + "\n- Ordinary sibling"
        let html = "<ol start=\"7\"><li><math display=\"block\" alttext=\""
            + display.dropFirst(2).dropLast(2).replacingOccurrences(of: "\n", with: "&#10;")
            + "\"><mi>Visible math</mi></math></li><li>Ordinary sibling</li></ol>"
        let imported = try await PicoDocsEngine.convert(data: Data(html.utf8), filename: "list.html", enhanceReadability: false)
        for (result, marker, indent) in [(ConverterResult(sections: [.init(markdown: authored)]), "-", "  "), (imported, "7.", "   ")] {
            let plain = try DocumentRenderer.render(result, to: .plaintext)
            #expect(plain.contains(marker + "\n" + indent + display.replacingOccurrences(of: "\n", with: "\n" + indent)))
            #expect(try DocumentRenderer.render(result, to: .html).contains("<p>" + display + "</p>"))
            #expect(plain.contains("Ordinary sibling"))
        }
    }

    @Test("Multiline display MathML stays opaque inside a blockquote")
    func quotedDisplayMath() async throws {
        let display = #"""
        $$\{x\}% keep comment and its fake $$
        |y|+\{z\}$$
        """#
        let html = """
        <blockquote>
        <p>Before <strong>the equation</strong></p>
        <math display="block"><semantics><mi>visible</mi><annotation encoding="application/x-tex">\(display.dropFirst(2).dropLast(2))</annotation></semantics></math>
        <p>After <em>the equation</em></p>
        </blockquote>
        """
        let result = try await PicoDocsEngine.convert(data: Data(html.utf8), filename: "quote.html", enhanceReadability: false)
        #expect(result.markdown().contains("> " + display.replacingOccurrences(of: "\n", with: "\n> ")))
        let plaintext = try DocumentRenderer.render(result, to: .plaintext)
        #expect(plaintext.contains(display))
        let rendered = try DocumentRenderer.render(result, to: .html)
        #expect(rendered.contains("<blockquote>Before <strong>the equation</strong><br>"))
        #expect(rendered.contains(display))
        #expect(rendered.contains("After <em>the equation</em></blockquote>"))

        let equationLines = display.components(separatedBy: "\n")
        for (format, path, tag, separator) in [
            (ExportableFileType.docx, "word/document.xml", "w:t", "<w:br/>"),
            (.pptx, "ppt/slides/slide1.xml", "a:t", "</a:p>"),
        ] {
            let data = try PicoDocsEngine.write(result, to: format)
            let archive = try Archive(data: data, accessMode: .read)
            let bytes = try ZIPEntryReader.read(archive, path: path)
            let xml = String(decoding: try #require(bytes), as: UTF8.self)
            let document = try SwiftSoup.parse(xml, "", SwiftSoup.Parser.xmlParser())
            let text = try document.getElementsByTag(tag).array().map { try $0.text(trimAndNormaliseWhitespace: false) }
            let first = try #require(text.firstIndex(of: equationLines[0]))
            #expect(text.indices.contains(first + 1) && text[first + 1] == equationLines[1])
            let firstLine = try #require(xml.range(of: equationLines[0]))
            let continuation = try #require(xml.range(of: equationLines[1], range: firstLine.upperBound..<xml.endIndex))
            #expect(xml[firstLine.upperBound..<continuation.lowerBound].contains(separator))
            if format == .docx { #expect(xml.contains(#"<w:pStyle w:val="Quote"/>"#)) }
        }

        #if canImport(AppKit) || canImport(UIKit)
        let attributed = try AttributedStringDocumentBuilder.attributedString(from: result)
        #expect(attributed.string.contains(display))
        let rtf = try PicoDocsEngine.write(result, to: .rtf)
        let roundTrip = try await PicoDocsEngine.convert(data: rtf, filename: "quote.rtf")
        #expect(roundTrip.markdown().contains("> " + display.replacingOccurrences(of: "\n", with: "\n> ")))
        #expect(try DocumentRenderer.render(roundTrip, to: .plaintext).contains(display))
        #endif
    }

    @Test("TeX quotes and verbatim punctuation remain opaque", arguments: [true, false])
    func inlineTeXQuotesAndVerbatim(_ enhanceReadability: Bool) async throws {
        let quotes = #"\text{``yes''}+\{x\}"#
        let verbatim = #"\verb|$|+\verb*+a%$b++\{y\}"#
        let source = """
        <article>
        <p>This paragraph anchors the example in a real article and keeps sufficient ordinary text around the inline
        equations to test the complete reader conversion with each Readability setting.</p>
        <p>The quotation <math alttext="\(quotes)"><mi>quote</mi></math><code>nearby</code> stays literal.</p>
        <p>The verbatim example <mjx-container><mjx-math aria-hidden="true">visual copy</mjx-math><mjx-assistive-mml>
        <math><semantics><mi>verbatim</mi><annotation encoding="application/x-tex">\(verbatim)% discard this comment
        +z</annotation></semantics></math></mjx-assistive-mml></mjx-container> stays readable.</p>
        </article>
        """
        let result = try await PicoDocsEngine.convert(
            data: Data(source.utf8), filename: "inline-tex.html", enhanceReadability: enhanceReadability
        )
        let quotedMath = "$\(quotes)$"
        let verbatimMath = "$\(verbatim)+z$"
        let html = try DocumentRenderer.render(result, to: .html)
        let visibleHTML = try SwiftSoup.parse(html).body()?.text() ?? ""
        for output in [result.markdown(), try DocumentRenderer.render(result, to: .plaintext), visibleHTML] {
            #expect(output.contains(quotedMath))
            #expect(output.contains(verbatimMath))
            #expect(!output.contains("discard this comment"))
            #expect(!output.contains("visual copy"))
        }
        #expect(try SwiftSoup.parse(html).select("code").array().map { try $0.text() } == ["nearby"])
        for (format, path) in [(ExportableFileType.docx, "word/document.xml"), (.pptx, "ppt/slides/slide1.xml")] {
            let data = try PicoDocsEngine.write(result, to: format)
            let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
            let bytes = try ZIPEntryReader.read(archive, path: path)
            let xml = String(decoding: try #require(bytes), as: UTF8.self)
            #expect(xml.contains(quotedMath))
            #expect(xml.contains(verbatimMath))
        }
    }

    @Test("An outer math dollar can immediately follow a verbatim dollar delimiter")
    func verbatimDollarDelimiter() {
        let source = #"$\verb$literal$$"#
        let output = MarkdownTableCell.mapCodeSpans(source, code: { $0 }, math: { "<math>\($0)</math>" }, plain: { $0 })
        #expect(output == "<math>\(source)</math>")
        #expect(MarkdownInlineParser.parse(source) == [.code(source)])
    }

    @Test("Nested text-mode math preserves the outer equation", arguments: [true, false])
    func nestedTextModeMath(_ enhanceReadability: Bool) async throws {
        let tex = #"\text{cost \} $5$ and \textbf{\verb|}| bonus $2$}}+\{x\}"#
        let formula = "$\(tex)$"
        let source = """
        <article>
        <p>This paragraph gives the reader enough ordinary article text to distinguish the body of the page and keep the equation with its surrounding content during readability extraction.</p>
        <p>Estimate <math alttext="\(tex)"><mi>visible estimate</mi></math> before checkout.</p>
        </article>
        """
        let result = try await PicoDocsEngine.convert(
            data: Data(source.utf8), filename: "nested-tex.html", enhanceReadability: enhanceReadability
        )
        #expect(result.markdown().contains(formula))
        for type in [ExportFileType.html, .plaintext] {
            #expect(try DocumentRenderer.render(result, to: type).contains(formula))
        }
        for (format, path) in [(ExportableFileType.docx, "word/document.xml"), (.pptx, "ppt/slides/slide1.xml")] {
            let data = try PicoDocsEngine.write(result, to: format)
            let bytes = try ZIPEntryReader.read(Archive(data: data, accessMode: .read, pathEncoding: nil), path: path)
            #expect(String(decoding: try #require(bytes), as: UTF8.self).contains(formula))
        }
    }

    @Test("Rejected outer equations keep Markdown links and code with bounded math scans")
    func rejectedNestedMathSearchesStayBounded() {
        let argument = #"\text{[Read](https://docs.example) `code` $5$}"#
        let repetitions = 2_048
        let source = "$x" + String(repeating: argument, count: repetitions) + "$1\n\n$a{b$ and $z$"
        let metrics = MarkdownTableCell.ScanMetrics()
        let output = MarkdownTableCell.mapCodeSpans(
            source, keepDelimiters: false, code: { "<code>\($0)</code>" },
            math: { "<math>\($0)</math>" }, scanMetrics: metrics, plain: { $0 }
        )
        #expect(output.components(separatedBy: "<code>code</code>").count - 1 == repetitions)
        #expect(output.components(separatedBy: "<math>").count - 1 == 2)
        let inline = MarkdownInlineParser.parse(source)
        #expect(inline.contains(.link(label: [.text("Read")], destination: "https://docs.example")))
        #expect(inline.contains(.code("$a{b$")))
        #expect(inline.last == .code("$z$"))
        #expect(metrics.mathScalars < source.unicodeScalars.count * 3)
    }

    @Test("Table display equations unfold after TeX comment removal")
    func displayTableMathDropsComments() async throws {
        let source = #"""
        <table><tr><th>Formula</th><th>Unit</th></tr>
        <tr><td><math display="block"><semantics><mi>x</mi><annotation encoding="application/x-tex">
        x\%+\verb|%$|% discard this comment and its fake $$
            +\{y\}
        </annotation></semantics></math></td><td>kg</td></tr></table>
        """#
        let result = try await PicoDocsEngine.convert(
            data: Data(source.utf8), filename: "table-equation.html", enhanceReadability: false
        )
        let formula = #"$$x\%+\verb|%$|+\{y\}$$"#
        #expect(result.markdown().contains(#"| $$x\%+\verb\|%$\|+\{y\}$$ | kg |"#))
        for type in [ExportFileType.html, .plaintext] {
            let output = try DocumentRenderer.render(result, to: type)
            #expect(output.contains(formula))
            #expect(!output.contains("discard this comment"))
        }
        let data = try PicoDocsEngine.write(result, to: .docx)
        let bytes = try ZIPEntryReader.read(Archive(data: data, accessMode: .read, pathEncoding: nil), path: "word/document.xml")
        #expect(String(decoding: try #require(bytes), as: UTF8.self).contains(formula))
    }

    @Test("Rejected math candidates do not rescan literal dollars in verbatim tokens")
    func rejectedVerbatimMathSearchesStayBounded() {
        let tokens = String(repeating: #"\verb|a$b|"#, count: 2_048)
        let unfinished = "$x" + tokens + "$1"
        let nextLine = #"$x\verb!unfinished$1"#
        let source = "\(unfinished)\n\(nextLine)\n! and $z$"
        let metrics = MarkdownTableCell.ScanMetrics()
        let output = MarkdownTableCell.mapCodeSpans(
            source, code: { $0 }, math: { "<math>\($0)</math>" }, scanMetrics: metrics, plain: { $0 }
        )
        #expect(output == "\(unfinished)\n\(nextLine)\n! and <math>$z$</math>")
        #expect(MarkdownInlineParser.parse(source).last == .code("$z$"))
        #expect(metrics.mathScalars < source.unicodeScalars.count * 2)
    }

    @Test("Prices and escaped dollars stay distinct from math")
    func dollarsOutsideMath() async throws {
        let imported = try await fullBodyMarkdown("<p>The literal $rate$ is a placeholder.</p>")
        #expect(imported == #"The literal \$rate\$ is a placeholder."#)
        let destination = "https://quotes.example/$usd$"
        let markdown = #"Prices **$20** and **$35**. Escaped \$fee. Code `$\{x\}$`. [Quotes]("# + destination + ")."
        let result = ConverterResult(sections: [.init(markdown: markdown)])
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("Prices <strong>$20</strong> and <strong>$35</strong>. Escaped $fee."))
        #expect(html.contains(#"<code>$\{x\}$</code>"#))
        #expect(html.contains("<a href=\"\(destination)\">Quotes</a>"))
        let inlines = MarkdownInlineParser.parse(markdown)
        #expect(inlines.plainText == #"Prices $20 and $35. Escaped $fee. Code $\{x\}$. Quotes."#)
        #expect(inlines.contains(.link(label: [.text("Quotes")], destination: destination)))
    }

    @Test("Math does not replace adjacent Office code spans or link destinations")
    func mathWithAdjacentCodeAndLinks() throws {
        let inlines = MarkdownInlineParser.parse("$x$`foo`$y$")
        #expect(inlines == [.code("$x$"), .code("foo"), .code("$y$")])

        let destination = "https://quotes.example/$usd$"
        for target in [destination + " \"Rates\"", "  " + destination, " <\(destination)> 'Rates'"] {
            let inlines = MarkdownInlineParser.parse("[Quotes](\(target)) and $x$")
            #expect(inlines.contains(.link(label: [.text("Quotes")], destination: destination)))
            #expect(inlines.last == .code("$x$"))
        }
    }

    @Test("Math honors surrounding link labels and destinations")
    func mathKeepsSurroundingLinks() {
        let equation = #"$\operatorname{E}[X](\{y\})$"#
        let url = "https://quotes.example/$usd$"
        let linkWithMath = "[Expected \(equation)](\(url))"
        let scan = MarkdownTableCell.mapCodeSpans(linkWithMath, code: { $0 }, math: { "<math>\($0)</math>" }, plain: { $0 })
        #expect(scan == "[Expected <math>\(equation)</math>](\(url))")
        #expect(MarkdownInlineParser.parse(linkWithMath) == [.link(label: [.text("Expected "), .code(equation)], destination: url)])

        let nestedEquation = #"$\text{cost $5$}+\{x\}$"#
        #expect(MarkdownInlineParser.parse("[\(nestedEquation)](\(url))") == [.link(label: [.code(nestedEquation)], destination: url)])

        let partialArgument = #"[$\text{inside](https://docs.example) outside}+\{x\}$"#
        let partialScan = MarkdownTableCell.mapCodeSpans(partialArgument, code: { $0 }, math: { "<math>\($0)</math>" }, plain: { $0 })
        #expect(partialScan == partialArgument)
        #expect(MarkdownInlineParser.parse(partialArgument).contains(
            .link(label: [.text(#"$\text{inside"#)], destination: "https://docs.example")
        ))

        for prose in ["Cost $25 or [Rates](\(url))", "[Cost $25](\(url))"] {
            let source = "\(prose) and $x$"
            let scan = MarkdownTableCell.mapCodeSpans(source, code: { $0 }, math: { "<math>\($0)</math>" }, plain: { $0 })
            #expect(scan == "\(prose) and <math>$x$</math>")
            let inlines = MarkdownInlineParser.parse(source)
            #expect(inlines.contains { node in
                guard case .link(_, let destination) = node else { return false }
                return destination == url
            })
            #expect(inlines.last == .code("$x$"))
        }
    }

    @Test("HTML and plain text retain adjacent equation and code content")
    func importedMathBesideCode() async throws {
        let html = #"<p><math alttext="x"><mi>x</mi></math><code>foo</code><math alttext="y"><mi>y</mi></math></p>"#
        let result = try await PicoDocsEngine.convert(
            data: Data(html.utf8), filename: "equations.html", enhanceReadability: false
        )
        #expect(try DocumentRenderer.render(result, to: .plaintext) == "$x$foo$y$")
        #expect(try DocumentRenderer.render(result, to: .html).contains("$x$<code>foo</code>$y$"))
    }

    @Test("Link title searches inspect a bounded number of scalars")
    func mathLinkTitleSearchesStayBounded() {
        let unfinished = String(repeating: "[label](target (title ", count: 2_048)
        let whitespace = String(repeating: " ", count: 8_192)
        let link = #"[Later](<https://docs.example/$price$> (details \) kept))"#
        let source = "\(unfinished)\n\(unfinished))\(whitespace)invalid\n\(link) and $x$"
        let metrics = MarkdownTableCell.ScanMetrics()
        let output = MarkdownTableCell.mapCodeSpans(
            source, code: { $0 }, math: { "<math>\($0)</math>" }, scanMetrics: metrics, plain: { $0 }
        )
        #expect(output == source.replacingOccurrences(of: "$x$", with: "<math>$x$</math>"))
        #expect(metrics.inspectedScalars > 0)
        #expect(metrics.inspectedScalars < source.unicodeScalars.count * 20)
    }

    @Test("Title checkpoints retain escaped quotes and parentheses")
    func mathLinkTitleCheckpointsPreserveEscapes() {
        let padding = String(repeating: "a", count: 600)
        for (open, close) in [("\"", "\""), ("'", "'"), ("(", ")")] {
            let escaped = "\\" + close
            let link = "[Read](<https://docs.example/$price$> \(open)\(padding)\(escaped) detail\(close))"
            let source = "\(link) and $x$"
            let output = MarkdownTableCell.mapCodeSpans(source, code: { $0 }, math: { "<math>\($0)</math>" }, plain: { $0 })
            #expect(output == "\(link) and <math>$x$</math>")
        }
    }

    @Test("Table escapes protect pipe structure and round-trip literal TeX")
    func mathInTableCells() async throws {
        let html = #"<table><tr><th>Pipe</th><th>TeX command</th></tr><tr><td><math alttext="a|b"><mi>a</mi></math></td><td><math alttext="a\|b"><mi>a</mi></math></td></tr><tr><td><math alttext="\verb|a\b$c|+\{y\}"><mi>a</mi></math></td><td>ordinary</td></tr></table>"#
        let result = try await PicoDocsEngine.convert(
            data: Data(html.utf8), filename: "equations.html", enhanceReadability: false
        )
        #expect(result.markdown().contains(#"| $a\|b$ | $a\\\|b$ |"#))
        #expect(result.markdown().contains(#"| $\verb\|a\b$c\|+\{y\}$ | ordinary |"#))
        for format in [ExportFileType.html, .plaintext] {
            let rendered = try DocumentRenderer.render(result, to: format)
            #expect(rendered.contains("$a|b$"))
            #expect(rendered.contains(#"$a\|b$"#))
            #expect(!rendered.contains(#"$a\\\|b$"#))
            #expect(rendered.contains(#"$\verb|a\b$c|+\{y\}$"#))
        }
        let data = try PicoDocsEngine.write(result, to: .docx)
        let archive = try Archive(data: data, accessMode: .read)
        let bytes = try ZIPEntryReader.read(archive, path: "word/document.xml")
        let xml = String(decoding: try #require(bytes), as: UTF8.self)
        #expect(xml.contains("$a|b$"))
        #expect(xml.contains(#"$a\|b$"#))
        #expect(xml.contains(#"$\verb|a\b$c|+\{y\}$"#))
    }

    @Test("Tables render as Markdown pipe tables")
    func tables() async throws {
        let md = try await fullBodyMarkdown(
            "<html><body><table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table></body></html>"
        )
        #expect(md.contains("| A | B |"))
        #expect(md.contains("| 1 | 2 |"))
    }
}

@Suite("Readability extraction")
struct ReadabilityExtractionTests {

    private func readerMarkdown(_ html: String) async throws -> String {
        try await PicoDocsEngine.convert(
            data: Data(html.utf8),
            filename: "article.html",
            mimeType: "text/html",
            enhanceReadability: true
        ).markdown()
    }

    @Test("Readability recovers prose around a high-scoring nested introduction", arguments: [
        ("article", ""),
        ("div", " class=\"story-body\""),
        ("div", ""),
    ])
    func readabilityRecoverNestedSections(_ tag: String, _ attributes: String) async throws {
        let introduction = String(repeating: "This introduction describes the workshop, the venue, the tools, the schedule, the supplies, and the equipment visitors should bring. ", count: 5)
            .trimmingCharacters(in: .whitespaces)
        let firstStep = "Prepare a clean workspace, spread out a protective cloth, and sort the materials by size before beginning the morning session."
        let lastStep = "At the end of the workshop, return unused materials to the labeled boxes and leave the completed project near the window to dry."
        let html = """
        <main><\(tag)\(attributes)>
          <div class="step"><div><div><p>\(introduction)</p></div></div></div>
          <div class="related"><p><a href="/catalog">Unrelated recommendations and more products to review before attending the workshop.</a></p></div>
          <div class="step"><div><p>\(firstStep)</p><ul><li>Protective cloth</li><li>Storage boxes</li></ul>
              <div class="related-content"><p><a href="/catalog">More products unrelated to the instructions</a></p></div>
          </div></div>
          <div class="step"><div><p>\(lastStep) See <a class="related-citation" href="/handbook">the workshop handbook</a>.</p></div></div>
        </\(tag)></main>
        """
        let markdown = try await readerMarkdown(html)
        #expect(markdown.contains(introduction))
        #expect(markdown.contains(firstStep))
        #expect(markdown.contains(lastStep))
        #expect(markdown.contains("Protective cloth"))
        #expect(!markdown.contains("Unrelated recommendations"))
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.textContent.contains(firstStep))
        #expect(readable.textContent.contains(lastStep))
        #expect(!readable.textContent.contains("Unrelated recommendations"))
        #expect(!readable.textContent.contains("More products unrelated to the instructions"))
        #expect(!markdown.contains("More products unrelated to the instructions"))
        #expect(markdown.contains("[the workshop handbook](/handbook)"))
        #expect(readable.textContent.contains("the workshop handbook"))
    }

    @Test("A named recovery wrapper cannot admit an article nested inside the selected article")
    func readabilityRecoveryExcludesNestedArticleInsideNamedWrapper() async throws {
        let introduction = String(repeating: "This introduction describes the workshop, the venue, the tools, the schedule, the supplies, and the equipment visitors should bring. ", count: 10)
            .trimmingCharacters(in: .whitespaces)
        let contribution = String(repeating: "A separate reader's contribution explains how to clean antiques using supplies that may be found in hardware stores. ", count: 4)
        let html = """
        <article><div class="article-content">
          <div><div><div><p>\(introduction)</p></div></div></div>
          <article><p>\(contribution)</p></article>
        </div></article>
        """
        #expect(try await readerMarkdown(html) == introduction)
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.textContent == introduction)
    }

    @Test("Recovery stays inside the selected semantic article", arguments: [
        ("article", "", 0),
        ("article", "", 1),
        ("article", "", 2),
        ("div", " role=\"article\"", 2),
    ])
    func readabilityRecoveryStaysInsideArticle(_ tag: String, _ attributes: String, _ wrapperCount: Int) async throws {
        let article = String(repeating: "The city catalog lists new public works, library hours, community programs, bus schedules, and dates for the summer workshops. ", count: 10)
            .trimmingCharacters(in: .whitespaces)
        let body = String(repeating: "<div>", count: wrapperCount) + "<p>\(article)</p>"
            + String(repeating: "</div>", count: wrapperCount)
        let profile = String(repeating: "The author grew up in Cedar Grove and spent twenty years designing furniture for local clients. ", count: 4)
        let html = """
        <div class="story-content">
          <div><\(tag)\(attributes)>\(body)</\(tag)></div>
          <section><p>\(profile)</p></section>
        </div>
        """
        #expect(try await readerMarkdown(html) == article)
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.textContent == article)
    }

    private enum ProseRemainder: CaseIterable {
        case none, links, narrative
    }

    @Test("Recovery measures only prose outside the selected quote or list subtree", arguments: [
        ("blockquote", ProseRemainder.none),
        ("li", ProseRemainder.none),
        ("blockquote", ProseRemainder.links),
        ("li", ProseRemainder.links),
        ("blockquote", ProseRemainder.narrative),
        ("li", ProseRemainder.narrative),
    ])
    private func readabilityRecoveryMeasuresNewProse(_ tag: String, _ remainder: ProseRemainder) async throws {
        let article = String(repeating: "The city catalog lists new public works, library hours, community programs, bus schedules, and dates for the summer workshops. ", count: 5)
            .trimmingCharacters(in: .whitespaces)
        let neighbor = "A short notice explains which entrance opens before the morning session."
        let additional = String(repeating: "Instructors will collect notes from participants before outlining their next assignment. ", count: 3)
        let inline = "the final workshop"
        let additionalHTML: String
        switch remainder {
        case .none: additionalHTML = ""
        case .links: additionalHTML = "<a href=\"/catalog\">\(String(additional.prefix(120)))</a>"
        case .narrative: additionalHTML = "\(additional)<em>\(inline)</em>"
        }
        let container = "<\(tag)><div><div><p>\(article)</p></div></div>\(additionalHTML)</\(tag)>"
        let html = "<article>\(tag == "li" ? "<ul>\(container)</ul>" : container)<p>\(neighbor)</p></article>"

        let markdown = try await readerMarkdown(html)
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        let recovered = remainder == .narrative
        #expect(markdown.contains("The city catalog lists new public works"))
        #expect(readable.textContent.contains(article))
        #expect(markdown.contains(neighbor) == recovered)
        #expect(readable.textContent.contains(neighbor) == recovered)
        if recovered {
            #expect(markdown.contains("Instructors will collect notes from participants before outlining their next assignment"))
            #expect(markdown.contains("*\(inline)*"))
            #expect(readable.textContent.contains(inline))
        }
    }

    @Test("Repeated sections cannot borrow prose from unrelated siblings", arguments: [false, true])
    func readabilityRecoveryKeepsMatchingPeers(_ substantialPeers: Bool) async throws {
        let article = String(repeating: "The city catalog lists new public works, library hours, community programs, bus schedules, and dates for the summer workshops. ", count: 5)
            .trimmingCharacters(in: .whitespaces)
        let first = "Prepare a clean workspace and arrange the materials."
        let second = "Return the unused materials to the labeled storage boxes."
        let continuation = " Participants have enough time to compare their work with the samples before moving to the next exercise."
        let profile = "The instructor was born in Cedar Grove. She writes novels, designs furniture, and maintains a small farm."
        let bio = String(repeating: profile + " ", count: 3)
        let html = """
        <main><div>
          <div class="step"><div><div><p>\(article)</p></div></div></div>
          <div class="step"><div><p>\(first)\(substantialPeers ? continuation : "")</p></div></div>
          <div class="instructor-profile"><p>\(bio)</p></div>
          <div class="step"><div><p>\(second)\(substantialPeers ? continuation : "")</p></div></div>
        </div></main>
        """
        let markdown = try await readerMarkdown(html)
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(markdown.contains(first) == substantialPeers)
        #expect(markdown.contains(second) == substantialPeers)
        #expect(!markdown.contains(profile))
        #expect(readable.textContent.contains(first) == substantialPeers)
        #expect(readable.textContent.contains(second) == substantialPeers)
        #expect(!readable.textContent.contains(profile))
    }

    @Test("Readability excludes an independent nested article during recovery", arguments: [
        ("article", ""),
        ("div", " role=\"article\""),
    ])
    func readabilityRecoveryExcludesIndependentArticle(_ tag: String, _ attributes: String) async throws {
        let article = String(repeating: "The city catalog lists new public works, library hours, community programs, bus schedules, and dates for the summer workshops. ", count: 5)
            .trimmingCharacters(in: .whitespaces)
        let recommendation = String(repeating: "A reader wrote this independent contribution about restoring antique bicycles in a private workshop. ", count: 3)
        let html = """
        <\(tag)\(attributes)>
          <div><div><p>\(article)</p></div></div>
          <article><p>\(recommendation)</p></article>
        </\(tag)>
        """
        #expect(try await readerMarkdown(html) == article)
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.textContent == article)
    }

    @Test("A longer comment thread cannot replace or extend a short article", arguments: [
        ("article", " class=\"article\"", false),
        ("article", " class=\"article\"", true),
        ("div", " class=\"article\"", false),
        ("div", "", false),
    ])
    func readabilityRetriesPreserveShortArticle(_ tag: String, _ attributes: String, _ wrapReplies: Bool) async throws {
        let article = "The market will reopen in the town square on Saturday morning. Local growers and bakers return to their usual stalls for the first time since the renovation. The town has posted a map and confirmed the regular opening hours."
        let reply = "The unrelated comment thread discussed different roads, parks, school schedules, events, shops, and street names. The replies are long enough to dominate scoring once the comments wrapper is admitted."
        let replies = String(repeating: "<p>\(reply)</p>", count: 8)
        let thread = wrapReplies ? "<div>\(replies)</div>" : replies
        let html = "<\(tag)\(attributes)><p>\(article)</p></\(tag)><div class=\"comments\">\(thread)</div>"

        let markdown = try await readerMarkdown(html)
        #expect(markdown == article)
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.textContent == article)
    }

    @Test("Long nested sidebars cannot replace articles in nonsemantic wrappers", arguments: [
        "class=\"article\"",
        "id=\"post-content\"",
    ])
    func readabilityRetriesKeepNonsemanticArticle(_ attributes: String) async throws {
        let article = "The market will reopen in the town square on Saturday morning. Local growers and bakers return to their usual stalls for the first time since the renovation. The town has posted a map and confirmed the regular opening hours."
        let sidebar = "A separate directory lists roads, parks, school schedules, events, shops, and street names. The directory is updated each month, compiled from public notices, and organized by neighborhood."
        let paragraphs = String(repeating: "<p>\(sidebar)</p>", count: 8)
        let html = """
        <div \(attributes)><p>\(article)</p></div>
        <section class="sidebar"><div><div>\(paragraphs)</div></div></section>
        """
        #expect(try await readerMarkdown(html) == article)
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.textContent == article)
    }

    @Test("A narrower retry retains the initial article's editorial media", arguments: [
        ("<figure><img src=\"photo.jpg\" alt=\"Archive photo\"></figure>", "photo.jpg", "![Archive photo](photo.jpg)"),
        ("<video controls><source src=\"interview.mp4\"></video>", "interview.mp4", ""),
        ("<video controls></video>", "<video", ""),
    ])
    func readabilityRetriesRetainEditorialMedia(_ media: String, _ htmlMarker: String, _ markdownImage: String) async throws {
        let opening = "The city approved a new trail on Tuesday evening. Council members said the route will provide a safer path between the public library and the community gardens. Construction begins in the spring."
        let section = "The planning report describes the paving, drainage, signs, signals, lights, junctions, and benches that will go along the route."
        let paragraphs = String(repeating: "<p>\(section)</p>", count: 12)
        let html = """
        <article class="article">
        <div><p>\(opening)</p><section class="sidebar commentary">\(paragraphs)</section></div>
        \(media)</article>
        """

        let markdown = try await readerMarkdown(html)
        #expect(markdown.contains(opening))
        if !markdownImage.isEmpty { #expect(markdown.contains(markdownImage)) }
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.content.contains(htmlMarker))
        #expect(readable.textContent.contains(opening))
    }

    @Test("Retries recover omitted article text alongside an explicit comment section", arguments: ["article", "div"])
    func readabilityRetriesRecoverArticleContent(_ tag: String) async throws {
        let opening = "The city approved a new trail on Tuesday evening. Council members said the route will provide a safer path between the public library and the community gardens. Construction begins in the spring."
        let omitted = "The parks director described how the project will improve drainage, replace broken pavement, and add seating for people who use the trail. "
        let addition = String(repeating: omitted, count: 3)
        let closing = "The public library will publish a map when construction starts."
        let comment = "An unrelated comment thread about a previous meeting. "
        let html = """
        <\(tag) class="article"><p>\(opening)</p>
        <section class="sidebar commentary"><p>\(addition)</p></section>
        <p>\(closing)</p><figure><img data-src="trail-plan.png" alt="Trail plan"></figure></\(tag)>
        <div id="comments"><p>\(String(repeating: comment, count: 12))</p></div>
        """

        let markdown = try await readerMarkdown(html)
        #expect(markdown.contains(opening))
        #expect(markdown.contains(omitted.trimmingCharacters(in: .whitespaces)))
        #expect(!markdown.contains(comment.trimmingCharacters(in: .whitespaces)))
        #expect(markdown.contains("![Trail plan](trail-plan.png)"))
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        let expected = "\(opening) \(addition.trimmingCharacters(in: .whitespaces)) \(closing)"
        #expect(readable.textContent == expected)
        #expect(readable.content.contains("trail-plan.png"))
    }

    @Test("Retries preserve article attribution and exclude a site footer")
    func readabilityRetriesKeepOnlyArticleFooter() async throws {
        let article = "The museum has reopened its ceramics gallery. The new display includes archival photographs and a collection of early studio pieces. School groups can make reservations from next month."
        let attribution = "Reporting and photographs by the museum archive."
        let boilerplate = "Website terms cover external links, subscriptions, advertising, and general use. "
        let html = """
        <article class="article"><p>\(article)</p>
        <footer class="article-footer"><p>\(attribution)</p></footer></article>
        <footer id="footer"><p>\(String(repeating: boilerplate, count: 8))</p></footer>
        """

        let markdown = try await readerMarkdown(html)
        #expect(markdown.contains(article))
        #expect(markdown.contains(attribution))
        #expect(!markdown.contains(boilerplate.trimmingCharacters(in: .whitespaces)))
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        #expect(readable.textContent == "\(article) \(attribution)")
    }

    @Test("Keeps the article body, drops nav and footer boilerplate")
    func dropsBoilerplate() async throws {
        let html = """
        <html><head><title>Ignored</title></head><body>
        <nav class="navigation"><a href="/a">Home</a> <a href="/b">About</a> <a href="/c">Contact</a></nav>
        <div class="article-content">
        <h1>The Main Article</h1>
        <p>This is the first substantial paragraph of the article body. It has enough real,
        natural-language text to be recognized as the main content of the page rather than the
        navigation or boilerplate that surrounds it on a typical web page.</p>
        <p>This is the second substantial paragraph. It continues the article with several more
        sentences, so the scorer confidently selects this container as the article and emits it
        as the reader-mode Markdown output for downstream RAG use.</p>
        </div>
        <footer class="site-footer"><a href="/p">Privacy</a> <a href="/t">Terms</a></footer>
        </body></html>
        """
        let md = try await readerMarkdown(html)
        #expect(md.contains("The Main Article"))
        #expect(md.contains("first substantial paragraph"))
        #expect(!md.contains("Privacy"))
        #expect(!md.contains("Home"))
    }

    @Test("Keeps article media without admitting textless linked sibling images")
    func keepsArticleMediaWithoutLinkedPromos() async throws {
        let markdown = try await readerMarkdown("""
        <html><body>
        <p>This substantial article paragraph establishes the body as the reader-mode candidate.
        It describes the subject and keeps enough natural-language text in the selected element
        to make it possible to check which sibling elements survive pruning.</p>
        <p><img src="/photo.jpg" alt="Editorial photo"></p>
        <p><img data-src="/deferred.jpg" alt="Deferred editorial photo"></p>
        <p><a href="/shop"><img src="/banner.jpg" alt="Linked advertisement"></a></p>
        </body></html>
        """)
        #expect(markdown.contains("![Editorial photo](/photo.jpg)"))
        #expect(markdown.contains("![Deferred editorial photo](/deferred.jpg)"))
        #expect(!markdown.contains("/banner.jpg"))
    }

    @Test("Equal-scoring articles are selected in document order")
    func breaksCandidateTiesInDocumentOrder() async throws {
        let detail = String(repeating: "The paragraph explains the subject in detail, with enough words to be substantial. ", count: 8)
        let markdown = try await readerMarkdown("""
        <html><body>
        <section><div><div><p>Alpha. \(detail)</p></div></div></section>
        <section><div><div><p>Bravo. \(detail)</p></div></div></section>
        </body></html>
        """)
        #expect(markdown.contains("Alpha."))
        #expect(!markdown.contains("Bravo."))
    }

    @Test("Falls back to the whole body when every scoring attempt is too short")
    func fallsBackForShortDocuments() async throws {
        let html = "<html><body><p>A short page with a little text.</p></body></html>"
        #expect(ReadabilityScorer.parse(html, baseURI: "") == nil)
        let markdown = try await readerMarkdown(html)
        #expect(markdown.contains("A short page with a little text."))
    }

    @Test("Keeps the full body when the initial scoring pass has no candidate")
    func fallsBackWithoutAnInitialCandidate() async throws {
        let detail = String(repeating: "This side panel has more text than the minimum required to start scoring it. ", count: 8)
        let html = """
        <html><body>
        <h1>Full page heading</h1>
        <section class="sidebar"><div><div><p>\(detail)</p></div></div></section>
        </body></html>
        """
        #expect(ReadabilityScorer.parse(html, baseURI: "") == nil)
        let markdown = try await readerMarkdown(html)
        #expect(markdown.contains("Full page heading"))
        #expect(markdown.contains("This side panel"))
    }
}

@Suite("Readability compatibility")
struct ReadabilityCompatibilityTests {

    @Test("Legacy htmlString API returns a Readable")
    func legacyHTMLStringAPI() async throws {
        let html = """
        <html><head><title>Compatibility Article</title></head><body>
        <nav><a href="/home">Home</a> <a href="/about">About</a></nav>
        <article class="article-content">
        <h1>Compatibility Article</h1>
        <p>This compatibility paragraph gives the scorer enough real editorial
        text to identify this article as the main content instead of the
        navigation links around it. It deliberately uses several natural
        language clauses so the reader-mode scorer has a stable candidate.</p>
        <p>A second compatibility paragraph keeps the extracted content long
        enough for the pure-Swift Readability scorer and verifies that the
        public wrapper still returns the retained Readable model expected by
        older PicoDocs clients.</p>
        </article>
        </body></html>
        """

        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()

        #expect(readable.title == "Compatibility Article")
        #expect(readable.textContent.contains("second compatibility paragraph"))
        #expect(!readable.textContent.contains("Home"))
    }
}
