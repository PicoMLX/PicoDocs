//
//  HTMLConversionTests.swift
//  PicoDocsTests
//
//  HTML → Markdown (issue #2: HTML used to come back as raw markup) plus the
//  pure-Swift Readability extraction pass. Readability is exercised through the
//  engine so the integrated path (detect → convert → render) is covered.
//

import Foundation
import Testing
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
        <p>\(closing)</p></\(tag)>
        <div id="comments"><p>\(String(repeating: comment, count: 12))</p></div>
        """

        let markdown = try await readerMarkdown(html)
        #expect(markdown.contains(opening))
        #expect(markdown.contains(omitted.trimmingCharacters(in: .whitespaces)))
        #expect(!markdown.contains(comment.trimmingCharacters(in: .whitespaces)))
        let readability = await Readability(htmlString: html)
        let readable = try await readability.parse()
        let expected = "\(opening) \(addition.trimmingCharacters(in: .whitespaces)) \(closing)"
        #expect(readable.textContent == expected)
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
