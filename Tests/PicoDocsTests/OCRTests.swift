//
//  OCRTests.swift
//  PicoDocsTests
//
//  On-device Vision OCR: the standalone image converter and the PDF fallback for
//  image-only pages. Fixtures are generated in-process (text rendered to a
//  bitmap, and an image-only PDF) so the expected text is known and no binaries
//  are committed. Gated on `canImport(Vision)` — these only build/run on Apple
//  platforms where Vision is available (the CI target, macOS).
//

#if canImport(Vision)
import Foundation
import Testing
import CoreGraphics
import CoreText
import ImageIO
import UniformTypeIdentifiers
#if canImport(PDFKit)
import PDFKit
#endif
@testable import PicoDocs

@Suite("OCR (Vision)")
struct OCRTests {
    @Test func recognizedFrameTextSharesCodeContextAndRetainsPageGaps() throws {
        let literal = ConverterResult(sections: ImageOCRConverter.sections(from: [#"C:\*"#], filename: "scan.png"))
        for format in [ExportFileType.html, .plaintext] {
            #expect(try DocumentRenderer.render(literal, to: format).contains(#"C:\*"#))
        }
        let sections = ImageOCRConverter.sections(from:["```","",#"a\*b"#,"```"],filename:"frames.tiff")
        #expect(sections.map(\.pageRange) == [1...1,3...3,4...4])
        #expect(sections.allSatisfy { $0.metadata["extractionMethod"] == "vision-ocr" })
        let result = ConverterResult(sections:sections)
        for format in [ExportFileType.html,.plaintext] {
            let text = try DocumentRenderer.render(result,to:format)
            #expect(text.contains(#"a\*b"#)); #expect(!text.contains(#"a\\*b"#))
        }
    }

    @Test func PDFCodeFencesSpanPageBoundaries() async throws {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var box = CGRect(x:0,y:0,width:800,height:200)
        let context = CGContext(consumer:consumer,mediaBox:&box,nil)!
        let attributes: [CFString:Any] = [kCTFontAttributeName:CTFontCreateWithName("Courier" as CFString,28,nil)]
        for text in ["```", #"a\*b"#, "```"] {
            context.beginPDFPage(nil)
            context.textPosition = CGPoint(x:30,y:80)
            CTLineDraw(CTLineCreateWithAttributedString(CFAttributedStringCreate(nil,text as CFString,attributes as CFDictionary)!),context)
            context.endPDFPage()
        }
        context.closePDF()
        let result = try await PicoDocsEngine.convert(data:data as Data,filename:"pages.pdf")
        #expect(result.sections.count == 3)
        #expect(result.sections[1].pageRange == 2...2)
        for format in [ExportFileType.html,.plaintext] {
            let output = try DocumentRenderer.render(result,to:format)
            #expect(output.contains(#"a\*b"#)); #expect(!output.contains(#"a\\*b"#))
        }
    }


    @Test("Selectable PDF backslashes survive rendered exports")
    func selectablePDFLiteralBackslashes() async throws {
        let literal = ##"Path \* and \#"##
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var mediaBox = CGRect(x: 0, y: 0, width: 800, height: 200)
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        let attributes: [CFString: Any] = [kCTFontAttributeName: CTFontCreateWithName("Helvetica" as CFString, 28, nil)]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, literal as CFString, attributes as CFDictionary)!)
        context.textPosition = CGPoint(x: 30, y: 80)
        CTLineDraw(line, context)
        context.endPDFPage(); context.closePDF()
        let result = try await PicoDocsEngine.convert(data: data as Data, filename: "literal.pdf")
        for format in [ExportFileType.html,.plaintext,.csv] { #expect(try DocumentRenderer.render(result, to: format).contains(literal)) }
    }



    @Test("Image OCR converter extracts text from an image")
    func imageOCR() async throws {
        let png = Self.pngData(Self.makeTextImage("Hello Vision World"))
        let result = try await PicoDocsEngine.convert(data: png, filename: "scan.png")
        let md = result.markdown()
        #expect(md.localizedCaseInsensitiveContains("Hello"))
        #expect(md.localizedCaseInsensitiveContains("World"))
        #expect(result.sections.first?.metadata["extractionMethod"] == "vision-ocr")
    }

    private struct StubOCR: OCRService {
        var text: @Sendable (CGImage) -> String = { _ in "Text from the injected service" }

        func recognizeText(in image: CGImage, languages: [String]?) async throws -> String {
            text(image)
        }
    }

    private struct StructuredOCR: OCRService {
        let markdown: @Sendable (CGImage) -> String

        init(markdown: String) {
            self.init(markdown: { _ in markdown })
        }

        init(markdown: @escaping @Sendable (CGImage) -> String) {
            self.markdown = markdown
        }

        func recognizeText(in image: CGImage, languages: [String]?) async throws -> String { "Plain text fallback" }

        func recognize(in image: CGImage, languages: [String]?) async throws -> OCRResult {
            OCRResult(text: "Plain text fallback", markdown: markdown(image))
        }
    }

    private static let ocrTable = "| Product | Quantity |\n| --- | --- |\n| Green tea | 3 |"

    @Test func structuredImageOCRPreservesTablesAndRemovesUntrustedMarkup() async throws {
        let reply = """
        # Invoice

        \(Self.ocrTable)

        <b>Readable text</b>
        <script>
        removeThisScript()
        </script>
        <iframe src="https://media.example/embed"></iframe>
        ![local crop](missing.png) ![remote crop](https://media.example/image.png)
        [Unsafe](javascript&#58;invalid)
        """
        let png = Self.pngData(Self.makeTextImage("Source bitmap text"))
        let registry = DocumentConverterRegistry().registering(ImageOCRConverter(ocr: StructuredOCR(markdown: reply)))
        let result = try await PicoDocsEngine.convert(data: png, filename: "scan.png", registry: registry)
        let markdown = result.markdown()
        #expect(markdown.contains("# Invoice"))
        #expect(markdown.contains(Self.ocrTable))
        #expect(markdown.contains("Readable text"))
        for removed in ["<b>", "<script", "removeThisScript", "media.example", "missing.png", "javascript", "Plain text fallback"] {
            #expect(!markdown.contains(removed))
        }
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("<table>"))
        #expect(!html.contains("<img"))
    }

    @Test func structuredOCRRejectsOversizedOutputBeforeTrimming() async throws {
        let png = Self.pngData(Self.makeTextImage("Source bitmap text"))
        let ocr = StructuredOCR(markdown: String(repeating: "\n", count: 100_001))
        let registry = DocumentConverterRegistry().registering(ImageOCRConverter(ocr: ocr))
        await #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try await PicoDocsEngine.convert(data: png, filename: "scan.png", registry: registry)
        }
    }

    @Test func structuredOCRCodeStaysLiteralWhenItContainsAMediaReference() throws {
        var projection = OCRMarkdown()
        let source = "~~~\n```\n![plot](https://media.example/plot.png)\n~~~"
        let projected = try projection.project(OCRResult(text: "", markdown: source), pageNumber: 1)
        let result = ConverterResult(sections: [.init(markdown: projected.text)])
        #expect(projected.text.hasPrefix("````\n"))
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("<pre><code>"))
        #expect(!html.contains("<img"))

        let imageOnly = try projection.project(OCRResult(
            text: "![plot](https://media.example/plot.png)", markdown: "![plot](https://media.example/plot.png)"
        ), pageNumber: 2)
        #expect(imageOnly.text.isEmpty)
    }

    @Test func structuredOCRPreservesLiteralMarkupAndAutolinks() throws {
        let source = #"""
        Use `<account>`, \<b\>, and <account> as literal text.
        See <https://docs.example/account> or <help@docs.example>.
        Compare $25 at <https://quotes.example/$usd$> or <quotes$desk$@docs.example> with $\{x\}$.
        [Angle destination](<https://docs.example/search?q=a&b>)

        ```html
        <script>literalExample()</script>
        <account>
        ```

        <script type="text/javascript">
        removeThisScript()

        Also remove this line.
        </script>
        <b>Keep this text.</b>
        ![missing](https://media.example/private.png)
        """#
        var projection = OCRMarkdown()
        let projected = try projection.project(OCRResult(text: "", markdown: source), pageNumber: 1)
        let result = ConverterResult(sections: [.init(markdown: projected.text)])
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("Use <code>&lt;account&gt;</code>, &lt;b&gt;, and &lt;account&gt; as literal text."))
        #expect(html.contains("&lt;script&gt;literalExample()&lt;/script&gt;"))
        #expect(html.contains("<a href=\"https://docs.example/account\">https://docs.example/account</a>"))
        #expect(html.contains("<a href=\"mailto:help@docs.example\">help@docs.example</a>"))
        #expect(html.contains("<a href=\"https://quotes.example/$usd$\">https://quotes.example/$usd$</a>"))
        #expect(html.contains("<a href=\"mailto:quotes$desk$@docs.example\">quotes$desk$@docs.example</a>"))
        #expect(html.contains("Compare $25 at <a "))
        #expect(html.contains(#"with $\{x\}$."#))
        #expect(!projected.text.contains("data-picodocs-tex"))
        #expect(html.contains("<a href=\"https://docs.example/search?q=a&amp;b\">Angle destination</a>"))
        #expect(html.contains("Keep this text."))
        for removed in ["<script", "removeThisScript", "Also remove this line", "<img", "media.example"] {
            #expect(!html.contains(removed))
        }
    }

    @Test func structuredOCRKeepsTeXSeparateFromLiteralDollarsAndCode() throws {
        let formula = #"$\{x\}_i$"#
        let code = #"`price  $20`"#
        let display = #"""
        $$\begin{aligned}
        |x| &= \{y\} \\

        z &= 2
        \end{aligned}$$
        """#
        let source = "Formula " + formula + #" and literal \$x\_\{i\}\$. "#
            + code + " [Source](https://docs.example/math)"
            + "\n\n" + display
        var projection = OCRMarkdown()
        let page = try projection.project(OCRResult(text: "", markdown: source), pageNumber: 1)
        #expect(page.text.contains(formula))
        #expect(page.text.contains(#"\$x\_\{i\}\$"#))
        #expect(page.text.contains(code))
        #expect(page.text.contains("[Source](https://docs.example/math)"))
        #expect(page.text.contains(display))
        let result = ConverterResult(sections: [.init(markdown: page.text)])
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains(formula))
        #expect(html.contains("$x_{i}$. <code>price  $20</code>"))
        #expect(!html.contains("data-picodocs-tex"))
    }

    @Test func structuredOCRPreservesListOrdinalsAndCodeBlankLines() throws {
        let list = "42. First\n43. Second\n87. Jumped\n88. Fourth"
        let code = "a\n\n\nb"
        let source = "\(list)\n\n```\n\(code)\n```"
        var projection = OCRMarkdown()
        let page = try projection.project(OCRResult(text: "", markdown: source), pageNumber: 1)
        #expect(page.text.contains(list))
        #expect(page.text.contains("```\n\(code)\n```"))

        let result = ConverterResult(sections: [.init(markdown: page.text)])
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("<ol start=\"42\">"))
        #expect(html.contains("<li value=\"87\">Jumped</li>"))
        #expect(html.contains("<pre><code>\(code)</code></pre>"))
        #expect(try DocumentRenderer.render(result, to: .plaintext).contains(list))
    }

    @Test(arguments: [
        (#"`print("a  b")`"#, #"print("a  b")"#),
        ("`  x  `", " x "),
        ("`   `", "   "),
        ("` x`", " x"),
        ("`x `", "x "),
        ("`` `x` ``", "`x`"),
    ])
    func structuredOCRPreservesInlineCodeWhitespace(_ span: String, literal: String) throws {
        var projection = OCRMarkdown()
        let page = try projection.project(OCRResult(text: "", markdown: "Run \(span)."), pageNumber: 1)
        #expect(page.text == "Run \(span).")
        let result = ConverterResult(sections: [.init(markdown: page.text)])
        #expect(try DocumentRenderer.render(result, to: .plaintext) == "Run \(literal).")
        let escaped = try DocumentRenderer.boundedEscapeHTML(literal, maximumBytes: 1024)
        #expect(try DocumentRenderer.render(result, to: .html).contains("<code>\(escaped)</code>"))
    }

    @Test func structuredOCRKeepsCodeInHeadingsEmphasisLinksAndTables() async throws {
        let source = #"""
        # Run `print("a  b")`

        **Status `  x  `.** *Result `red  blue`.* [Open `x  y`](https://docs.example/code).

        | Value |
        | --- |
        | `left  \|  right` |
        """#
        let data = Self.pngData(Self.makeTextImage("Scan"))
        let registry = DocumentConverterRegistry().registering(ImageOCRConverter(ocr: StructuredOCR(markdown: source)))
        let result = try await PicoDocsEngine.convert(data: data, filename: "code.png", registry: registry)
        let markdown = result.markdown()
        #expect(markdown.contains(#"# Run `print("a  b")`"#))
        #expect(markdown.contains("**Status `  x  `.**"))
        #expect(markdown.contains("*Result `red  blue`.*"))
        #expect(markdown.contains("[Open `x  y`](https://docs.example/code)"))
        #expect(markdown.contains(#"| `left  \|  right` |"#))

        let plaintext = try DocumentRenderer.render(result, to: .plaintext)
        for literal in [#"print("a  b")"#, "Status  x .", "red  blue", "Open x  y", "left  |  right"] {
            #expect(plaintext.contains(literal))
        }

        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("<h1>Run <code>print(&quot;a  b&quot;)</code></h1>"))
        #expect(html.contains("<strong>Status <code> x </code>.</strong>"))
        #expect(html.contains("<em>Result <code>red  blue</code>.</em>"))
        #expect(html.contains(#"<a href="https://docs.example/code">Open <code>x  y</code></a>"#))
        #expect(html.contains("<td><code>left  |  right</code></td>"))
    }

    @Test func HTMLInlineCodeLineEndingsStayWithinTheirHeadingAndCell() async throws {
        let source = "<h1>Run <code>\na  b\nc\n</code></h1><table><tr><td><code>x  y\r\nz</code></td></tr></table>"
        let result = try await PicoDocsEngine.convert(data: Data(source.utf8), filename: "code.html", enhanceReadability: false)
        #expect(result.markdown().contains("# Run `  a  b c  `"))
        #expect(result.markdown().contains("| `x  y z` |"))
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("<h1>Run <code> a  b c </code></h1>"))
        #expect(html.contains("<th><code>x  y z</code></th>"))
    }

    @Test func structuredOCRPreservesGeneratedFootnotesAndSafeFormatting() throws {
        let source = #"""
        Revenue[^note] and costs[^note]. [Ordinary jump](#fn-note). Literal \[^note\] and `[^note]`.
        <sup class="footnote-ref"><a href="#fn-note">Impostor</a></sup>

        [^note]: **Excludes** *tax*. [Reference](https://docs.example/tax) and [Unsafe](javascript&#58;invalid).
            <script>removeNoteTracking()</script> ![Banner](https://media.example/banner.png) See detail[^detail].
        [^detail]: Read `10  20` units.
        """#
        var projection = OCRMarkdown()
        let page = try projection.project(OCRResult(text: "", markdown: source), pageNumber: 1)
        #expect(page.text.contains("Revenue[^ocr-1-note] and costs[^ocr-1-note]."))
        #expect(page.text.contains("[Ordinary jump](#fn-ocr-1-note)"))
        #expect(page.text.contains(#"\[^note\] and `[^note]`"#))
        #expect(page.text.components(separatedBy: "[^ocr-1-note]:").count == 2)
        #expect(page.text.contains("[^ocr-1-note]: **Excludes** *tax*."))
        #expect(page.text.contains("See detail[^ocr-1-detail]."))
        #expect(page.text.contains("[^ocr-1-detail]: Read `10  20` units."))

        let result = ConverterResult(sections: [.init(markdown: page.text)])
        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.components(separatedBy: ##"<sup class="footnote-ref"><a href="#fn-ocr-1-note">1</a></sup>"##).count == 3)
        #expect(html.components(separatedBy: #"id="fn-ocr-1-note""#).count == 2)
        #expect(html.contains(##"<a href="#fn-ocr-1-note">Ordinary jump</a>"##))
        #expect(html.contains("Impostor"))
        #expect(html.contains(#"<li id="fn-ocr-1-note"><strong>Excludes</strong> <em>tax</em>."#))
        #expect(html.contains(#"<a href="https://docs.example/tax">Reference</a> and Unsafe."#))
        #expect(html.contains(#"<li id="fn-ocr-1-detail">Read <code>10  20</code> units.</li>"#))
        for removed in ["javascript", "<img", "media.example", "removeNoteTracking", "<script"] {
            #expect(!page.text.contains(removed))
            #expect(!html.contains(removed))
        }
    }

    @Test(arguments: [#"a\]b"#, #"a"x"#, "tax&fees"])
    func structuredOCRPreservesEscapedFootnoteLabels(_ label: String) throws {
        let source = "Claim[^\(label)]\n\n[^\(label)]: The note."
        let expected = "Claim[^ocr-1-\(label)]\n\n[^ocr-1-\(label)]: The note."
        let canonical = ConverterResult(sections: [.init(markdown: expected)])
        var projection = OCRMarkdown()
        let page = try projection.project(OCRResult(text: "", markdown: source), pageNumber: 1)
        let projected = ConverterResult(sections: [.init(markdown: page.text)])
        #expect(try DocumentRenderer.render(projected, to: .plaintext) == "Claim[1]\n\n[1] The note.")
        #expect(try DocumentRenderer.render(projected, to: .html) == DocumentRenderer.render(canonical, to: .html))
    }

    @Test func structuredOCRPreservesLiteralAndSemanticBlockStarts() throws {
        let source = ##"""
        \# **Account number**

        \- Literal bullet

        3\. Literal ordinal

        \---

        A first line
        \# Literal on the next line

        # A real heading

        1. A real list

        > A real quote

        ---

        ```
        # Fenced code
        ```

        ``` ``inline`` ```
        """##
        var projection = OCRMarkdown()
        let page = try projection.project(OCRResult(text: "", markdown: source), pageNumber: 1)
        #expect(page.text.contains(##"\# **Account number**"##))
        #expect(page.text.contains(#"\- Literal bullet"#))
        #expect(page.text.contains(#"3\. Literal ordinal"#))

        let result = ConverterResult(sections: [.init(markdown: page.text)])
        let plaintext = try DocumentRenderer.render(result, to: .plaintext)
        #expect(plaintext.contains("# Account number"))
        #expect(plaintext.contains("- Literal bullet"))
        #expect(plaintext.contains("3. Literal ordinal"))
        #expect(plaintext.contains("# Literal on the next line"))

        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains("<p># <strong>Account number</strong></p>"))
        #expect(html.contains("<p>- Literal bullet</p>"))
        #expect(html.contains("<p>3. Literal ordinal</p>"))
        #expect(html.contains("<p>---</p>"))
        #expect(html.contains("<h1>A real heading</h1>"))
        #expect(html.contains("<li>A real list</li>"))
        #expect(html.contains("<blockquote>A real quote</blockquote>"))
        #expect(html.components(separatedBy: "<hr>").count == 2)
        #expect(html.contains("<pre><code># Fenced code</code></pre>"))
        #expect(html.contains("<p><code>``inline``</code></p>"))

        let ordinaryHTML = try HTMLToMarkdown.convert(html: "<p># Ordinary HTML handling</p>")
        #expect(ordinaryHTML.markdown == "# Ordinary HTML handling")
    }

    private static let pageFootnoteOCR = StructuredOCR { image in
        let label = image.width > image.height ? "First" : "Second"
        return "\(label) page[^1]. [Jump to note](#fn-1) or [Elsewhere](#elsewhere).\n\n[^1]: **\(label) note.**"
    }

    private static func expectDistinctPageFootnotes(_ result: ConverterResult) throws {
        #expect(result.sections.map(\.pageRange) == [1...1, 2...2])
        let markdown = result.markdown()
        #expect(markdown.contains("First page[^ocr-1-1]."))
        #expect(markdown.contains("Second page[^ocr-2-1]."))
        #expect(markdown.contains("[Jump to note](#fn-ocr-1-1)"))
        #expect(markdown.contains("[Jump to note](#fn-ocr-2-1)"))
        #expect(markdown.components(separatedBy: "[Elsewhere](#elsewhere)").count == 3)

        let plaintext = try DocumentRenderer.render(result, to: .plaintext)
        #expect(plaintext.contains("First page[1]."))
        #expect(plaintext.contains("Second page[2]."))
        #expect(plaintext.contains("[1] First note."))
        #expect(plaintext.contains("[2] Second note."))

        let html = try DocumentRenderer.render(result, to: .html)
        #expect(html.contains(##"href="#fn-ocr-1-1">1</a>"##))
        #expect(html.contains(##"href="#fn-ocr-2-1">2</a>"##))
        #expect(html.contains(#"<li id="fn-ocr-1-1"><strong>First note.</strong></li>"#))
        #expect(html.contains(#"<li id="fn-ocr-2-1"><strong>Second note.</strong></li>"#))
    }

    @Test func structuredMultiPageTIFFKeepsDistinctFootnotes() async throws {
        let tiff = Self.tiffData([
            Self.makeTextImage("First", width: 320, height: 160),
            Self.makeTextImage("Second", width: 160, height: 320),
        ])
        let registry = DocumentConverterRegistry().registering(ImageOCRConverter(ocr: Self.pageFootnoteOCR))
        let result = try await PicoDocsEngine.convert(data: tiff, filename: "notes.tiff", registry: registry)
        try Self.expectDistinctPageFootnotes(result)
    }

    @Test func structuredMultiPageTIFFRejectsExhaustedDocumentBudget() async throws {
        let tiff = Self.tiffData([Self.makeTextImage("First"), Self.makeTextImage("Second")])
        let markdown = "Start" + String(repeating: "\n", count: 55_000) + "End"
        let registry = DocumentConverterRegistry().registering(ImageOCRConverter(ocr: StructuredOCR(markdown: markdown)))
        await #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try await PicoDocsEngine.convert(data: tiff, filename: "scan.tiff", registry: registry)
        }
    }

    @Test func imageUsesInjectedOCRService() async throws {
        let png = Self.pngData(Self.makeTextImage("Source bitmap text"))
        let registry = DocumentConverterRegistry().registering(ImageOCRConverter(ocr: StubOCR()))
        let result = try await PicoDocsEngine.convert(data: png, filename: "scan.png", registry: registry)
        #expect(result.sections.map(\.markdown) == ["Text from the injected service"])
        #expect(result.sections.first?.metadata["extractionMethod"] == "ocr")
    }

    @Test("Image input with OCR disabled surfaces as unsupported")
    func imageOCRDisabled() async throws {
        let png = Self.pngData(Self.makeTextImage("Hello Vision World"))
        await #expect(throws: PicoDocsError.self) {
            _ = try await PicoDocsEngine.convert(data: png, filename: "scan.png", enableOCR: false)
        }
    }

    @Test("Multi-page TIFF sends each frame to OCR in page order")
    func multiPageTIFF() async throws {
        let tiff = Self.tiffData([
            Self.makeTextImage("First", width: 320),
            Self.makeTextImage("Second", width: 480),
        ])
        let converter = ImageOCRConverter(ocr: StubOCR { "Page width \($0.width)" })
        let info = StreamInfo(filename: "scan.tiff", utType: .tiff, detectedFormat: .image)
        let result = try await converter.convert(tiff, info: info)
        #expect(result.sections.map(\.markdown) == ["Page width 320", "Page width 480"])
        #expect(result.sections.map(\.pageRange) == [1...1, 2...2])
        #expect(result.sections.map { $0.metadata["extractionMethod"] } == ["ocr", "ocr"])
    }

    #if canImport(PDFKit)
    @Test("PDF OCR fallback recovers text from an image-only page")
    func pdfOCRFallback() async throws {
        let pdf = Self.imageOnlyPDF(Self.makeTextImage("Scanned Invoice Page"))
        let result = try await PicoDocsEngine.convert(data: pdf, filename: "scan.pdf")
        let md = result.markdown()
        #expect(md.localizedCaseInsensitiveContains("Invoice"))
        #expect(md.localizedCaseInsensitiveContains("Page"))
        #expect(result.sections.contains { $0.metadata["extractionMethod"] == "vision-ocr" })
    }

    @Test func visualSearchKeepsNativeCaptionAndOCR() async throws {
        for caption in ["7", "Revenue by region"] {
            let pdf = Self.imageOnlyPDF(Self.makeTextImage("Order 12345"), caption: caption)
            let registry = DocumentConverterRegistry().registering(PDFConverter.forVisualSearch(ocr: StubOCR()))
            let result = try await PicoDocsEngine.convert(data: pdf, filename: "scan.pdf", registry: registry)
            #expect(result.sections.map(\.markdown) == [caption, "Text from the injected service"])
            #expect(result.sections.first?.metadata["visualCandidate"] == "true")
            #expect(result.sections.allSatisfy { $0.pageRange == 1...1 })
            let normal = try await PicoDocsEngine.convert(data: pdf, filename: "scan.pdf")
            #expect(normal.sections.map(\.markdown) == [caption])
        }
    }

    @Test func visualSearchCanRenderAfterOCRFailure() async throws {
        struct Broken: OCRService {
            func recognizeText(in image: CGImage, languages: [String]?) async throws -> String {
                throw CocoaError(.fileReadUnknown)
            }
        }
        let pdf = Self.imageOnlyPDF(Self.makeTextImage("Order 12345"))
        let registry = DocumentConverterRegistry().registering(PDFConverter.forVisualSearch(ocr: Broken()))
        let result = try await PicoDocsEngine.convert(data: pdf, filename: "scan.pdf", registry: registry)
        #expect(result.sections.first?.metadata["ocrFailed"] == "true")
        #expect(result.sections.first?.pageRange == 1...1)
    }

    @Test func imageOnlyPDFUsesInjectedOCRService() async throws {
        let pdf = Self.imageOnlyPDF(Self.makeTextImage("Source bitmap text"))
        let registry = DocumentConverterRegistry().registering(PDFConverter(ocr: StubOCR()))
        let result = try await PicoDocsEngine.convert(data: pdf, filename: "scan.pdf", registry: registry)
        #expect(result.sections.map(\.markdown) == ["Text from the injected service"])
        #expect(result.sections.first?.metadata["extractionMethod"] == "ocr")
    }

    @Test("Image-only PDF with OCR disabled yields no text")
    func pdfOCRDisabled() async throws {
        let pdf = Self.imageOnlyPDF(Self.makeTextImage("Scanned Invoice Page"))
        await #expect(throws: PicoDocsError.emptyDocument) {
            _ = try await PicoDocsEngine.convert(data: pdf, filename: "scan.pdf", enableOCR: false)
        }
    }

    @Test("PDF mixes a selectable-text page with an OCR'd image-only page")
    func pdfMixedPages() async throws {
        let pdf = Self.textThenImagePDF(
            text: "Selectable Layer Text",
            image: Self.makeTextImage("Scanned Second Page")
        )
        let registry = DocumentConverterRegistry().registering(PDFConverter(ocr: StubOCR()))
        let result = try await PicoDocsEngine.convert(data: pdf, filename: "mixed.pdf", registry: registry)
        #expect(result.sections.map(\.pageRange) == [1...1, 2...2])
        #expect(result.sections.map { $0.metadata["extractionMethod"] } == ["pdfkit", "ocr"])
        #expect(result.sections.map(\.markdown) == ["Selectable Layer Text", "Text from the injected service"])
    }

    @Test func structuredPDFOCRKeepsThePageNumberAndMarkdownTable() async throws {
        let pdf = Self.textThenImagePDF(text: "Selectable Layer Text", image: Self.makeTextImage("Table scan"))
        let registry = DocumentConverterRegistry().registering(PDFConverter(ocr: StructuredOCR(markdown: Self.ocrTable)))
        let result = try await PicoDocsEngine.convert(data: pdf, filename: "mixed.pdf", registry: registry)
        #expect(result.sections.map(\.pageRange) == [1...1, 2...2])
        #expect(result.sections.map { $0.metadata["extractionMethod"] } == ["pdfkit", "ocr"])
        #expect(result.sections.map(\.markdown) == ["Selectable Layer Text", Self.ocrTable])
    }

    @Test func structuredMultiPagePDFKeepsDistinctFootnotes() async throws {
        let document = PDFDocument()
        let images = [
            Self.makeTextImage("First", width: 320, height: 160),
            Self.makeTextImage("Second", width: 160, height: 320),
        ]
        for (index, image) in images.enumerated() {
            let scanned = try #require(PDFDocument(data: Self.imageOnlyPDF(image)))
            let page = try #require(scanned.page(at: 0))
            document.insert(page, at: index)
        }
        let data = try #require(document.dataRepresentation())
        let registry = DocumentConverterRegistry().registering(PDFConverter(ocr: Self.pageFootnoteOCR))
        let result = try await PicoDocsEngine.convert(data: data, filename: "notes.pdf", registry: registry)
        try Self.expectDistinctPageFootnotes(result)
    }

    @Test func structuredPDFOCRRejectsBudgetExceededAfterSelectableText() async throws {
        let pdf = Self.textThenImagePDF(text: "Selectable text", image: Self.makeTextImage("Scanned page"))
        let markdown = String(repeating: "\n", count: 100_001)
        let registry = DocumentConverterRegistry().registering(PDFConverter(ocr: StructuredOCR(markdown: markdown)))
        await #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try await PicoDocsEngine.convert(data: pdf, filename: "scan.pdf", registry: registry)
        }
    }

    @Test("PDF OCR renders only the visible crop box")
    func pdfCropBox() throws {
        let image = Self.splitColorImage()
        let source = try #require(PDFDocument(data: Self.imageOnlyPDF(image)))
        let sourcePage = try #require(source.page(at: 0))
        sourcePage.setBounds(CGRect(x: 0, y: 0, width: 200, height: 100), for: .cropBox)
        let croppedData = try #require(source.dataRepresentation())
        let cropped = try #require(PDFDocument(data: croppedData))
        let page = try #require(cropped.page(at: 0))
        let rendered = try #require(PDFConverter.renderImage(of: page, dpi: 72))
        #expect(rendered.width == 200)
        #expect(rendered.height == 100)

        let sample = try #require(rendered.cropping(to: CGRect(x: 100, y: 50, width: 1, height: 1)))
        var pixel = [UInt8](repeating: 0, count: 4)
        try pixel.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            ))
            context.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        #expect(pixel[0] > 200 && pixel[1] < 30 && pixel[2] < 30)
    }

    @Test("PDF page rotation swaps the rendered OCR bitmap dimensions")
    func pdfRotationRendersSwappedDimensions() throws {
        // 4:1 landscape page; rotating 90° must yield a portrait OCR bitmap. Without
        // honoring the page rotation the bitmap stays landscape and clips content.
        let document = PDFDocument(data: Self.imageOnlyPDF(Self.makeTextImage("X", width: 800, height: 200)))!
        let page = document.page(at: 0)!

        let upright = try #require(PDFConverter.renderImage(of: page, dpi: 72))
        #expect(upright.width > upright.height)

        page.rotation = 90
        let rotated = try #require(PDFConverter.renderImage(of: page, dpi: 72))
        #expect(rotated.height > rotated.width)
    }
    #endif

    // MARK: - Fixture generation

    /// Renders `text` as crisp black-on-white into a CGImage (origin bottom-left).
    private static func makeTextImage(_ text: String, width: Int = 1000, height: Int = 260, fontSize: CGFloat = 72) -> CGImage {
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1),
        ]
        let attributed = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attributed)
        context.textPosition = CGPoint(x: 30, y: CGFloat(height) / 2 - fontSize / 3)
        CTLineDraw(line, context)
        return context.makeImage()!
    }

    /// PNG-encodes a CGImage.
    private static func pngData(_ image: CGImage) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.png.identifier as CFString, 1, nil
        )!
        CGImageDestinationAddImage(destination, image, nil)
        _ = CGImageDestinationFinalize(destination)
        return data as Data
    }

    /// Builds a single-page PDF whose only content is `image` — no text layer, so
    /// PDFKit extraction comes up empty and the OCR fallback runs.
    private static func imageOnlyPDF(_ image: CGImage, caption: String? = nil) -> Data {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var mediaBox = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
        context.beginPDFPage(nil)
        context.draw(image, in: mediaBox)
        if let caption {
            let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
            let attributed = CFAttributedStringCreate(nil, caption as CFString, [kCTFontAttributeName: font] as CFDictionary)!
            context.textPosition = CGPoint(x: 10, y: 20)
            CTLineDraw(CTLineCreateWithAttributedString(attributed), context)
        }
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// Encodes `pages` as a single multi-page TIFF.
    private static func tiffData(_ pages: [CGImage]) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.tiff.identifier as CFString, pages.count, nil
        )!
        for page in pages { CGImageDestinationAddImage(destination, page, nil) }
        _ = CGImageDestinationFinalize(destination)
        return data as Data
    }

    #if canImport(PDFKit)
    /// Two-page PDF: page 1 is a real selectable-text layer (drawn with CoreText,
    /// so `PDFPage.string` extracts it), page 2 is image-only (forces OCR).
    private static func textThenImagePDF(text: String, image: CGImage) -> Data {
        let data = NSMutableData()
        let consumer = CGDataConsumer(data: data as CFMutableData)!
        var mediaBox = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!

        context.beginPDFPage(nil)
        let font = CTFontCreateWithName("Helvetica" as CFString, 28, nil)
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(gray: 0, alpha: 1),
        ]
        let attributed = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attributed)
        context.textPosition = CGPoint(x: 40, y: mediaBox.height / 2)
        CTLineDraw(line, context)
        context.endPDFPage()

        context.beginPDFPage(nil)
        context.draw(image, in: mediaBox)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// Red below the crop boundary and blue above it.
    private static func splitColorImage() -> CGImage {
        let context = CGContext(
            data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 100, width: 200, height: 100))
        return context.makeImage()!
    }
    #endif
}
#endif
