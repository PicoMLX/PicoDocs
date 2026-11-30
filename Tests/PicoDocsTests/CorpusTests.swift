import Foundation
import Testing
@testable import PicoDocs

@Suite("Public test corpora")
struct CorpusTests {
    @Test("CSV records match csv-spectrum's reference output", arguments: [
        "comma_in_quotes", "empty", "empty_crlf", "escaped_quotes", "json", "newlines",
        "newlines_crlf", "quotes_and_newlines", "simple", "simple_crlf", "utf8",
    ])
    func csvSpectrum(_ name: String) async throws {
        let filename = "\(name).csv"
        let data = try Fixture.corpusData("csv-spectrum/\(filename)")
        let reference = try Fixture.corpusData("csv-spectrum/\(name).json")
        let expected = try JSONDecoder().decode([[String: String]].self, from: reference)
        let rows = CSVConverter.parseCSV(String(decoding: data, as: UTF8.self))
        let header = try #require(rows.first)
        let records = rows.dropFirst().map { Dictionary(uniqueKeysWithValues: zip(header, $0)) }
        #expect(records == expected)

        let result = try await PicoDocsEngine.convert(data: data, filename: filename)
        #expect(result.sections.map(\.kind) == [.table])
        let exported = try DocumentRenderer.render(result, to: .csv)
        #expect(CSVConverter.parseCSV(exported) == rows)
    }

    @Test("PPTX tables authored by python-pptx retain grid alignment across merged cells")
    func pptxMergedCellTables() async throws {
        let markdown = try await Self.markdown("python-pptx/tbl-cell.pptx")
        #expect(markdown.contains("| having custom margins | vert anchor is inherited | vert anchor is top | vert anchor is bottom |"))
        #expect(markdown.contains("| unladen swallows |  |  |  |"))
        #expect(markdown.contains("| a | b | c |\n| --- | --- | --- |\n| d | e | f |\n| g | h | i |"))
    }

    @Test("EPUB chapters retain spine order, headings, and lists")
    func epubChapters() async throws {
        let markdown = try await Self.markdown("tika/testEPUB.epub")
        let firstChapter = try #require(markdown.range(of: "# Chapter 1"))
        let secondChapter = try #require(markdown.range(of: "# Chapter 2"))
        #expect(firstChapter.lowerBound < secondChapter.lowerBound)
        #expect(markdown.contains("This is the text for chapter One"))
        #expect(markdown.contains("- First item\n- Second item"))
        #expect(markdown.contains("## Subchapter 2.1"))
    }

    @Test("Readability keeps image-only paragraphs and figures in the article")
    func readabilityMedia() async throws {
        let markdown = try await Self.markdown("readability/dev418.html")
        #expect(markdown.contains("# Readability Test"))
        let singleImage = try #require(markdown.range(of: #"## Single \<img\>"#))
        let singleFigure = try #require(markdown.range(of: #"## Single \<figure\>"#))
        let imageList = try #require(markdown.range(of: #"## \<ul\> List of \<img\>"#))
        let image = "![An image](florian-giorgio-P1U7-ZgKeOM-unsplash.jpg)"
        try #require(singleImage.upperBound <= singleFigure.lowerBound)
        try #require(singleFigure.upperBound <= imageList.lowerBound)
        #expect(markdown[singleImage.upperBound..<singleFigure.lowerBound].contains(image))
        #expect(markdown[singleFigure.upperBound..<imageList.lowerBound].contains("Caption of the figure"))
        #expect(markdown.components(separatedBy: image).count - 1 == 8)
        #expect(markdown.components(separatedBy: "Caption of the figure").count - 1 == 4)
    }

    @Test("Mozilla's lazy-image fixture recovers both image destinations")
    func readabilityLazyImages() async throws {
        let markdown = try await Self.markdown("readability/lazy-image-3.html")
        let destination = "https://p3-juejin.byteimg.com/tos-cn-i-k3u1fbpfcp/0579d17015b145a88dd93992c6447d7d~tplv-k3u1fbpfcp-watermark"
        #expect(markdown.contains("![performance.jpg](\(destination).jpg)"))
        #expect(markdown.contains("![performance.jpg](\(destination).png)"))
        #expect(markdown.components(separatedBy: "![performance.jpg](").count - 1 == 2)
    }

    @Test("Mozilla's MathJax fixture preserves equations and the prose around them", arguments: [true, false])
    func readabilityMathJax(_ enhanceReadability: Bool) async throws {
        let data = try Fixture.corpusData("readability/mathjax.html")
        let markdown = try await PicoDocsEngine.export(
            data: data, filename: "mathjax.html", to: .markdown, enhanceReadability: enhanceReadability
        )
        #expect(markdown.contains("When"))
        #expect(markdown.contains("a ≠ 0, there are two solutions to"))
        #expect(markdown.components(separatedBy: "a ≠ 0").count - 1 == 1)
        let display = "\n\nx = − b ± b 2 − 4 a c 2 a .\n\n"
        #expect(markdown.components(separatedBy: display).count - 1 == 1)
    }

    @Test("Keynote and Numbers extract content from a ZIP containing one package folder")
    func wrappedIWorkPackages() async throws {
        let keynote = try await Self.markdown("tika/testKeynote2018.key")
        #expect(keynote.contains("Libreoffice 6.2"))
        #expect(keynote.contains("Test running..."))

        let numbers = try await Self.markdown("numbers-parser/issue-32.numbers")
        #expect(numbers.contains("| First name | Last Name | Email | Registration Number | Vote Weight |"))
        #expect(numbers.contains("Testakis"))
    }

    @Test("Loose Pages components can be wrapped only in one package folder")
    func wrappedPagesPackage() async throws {
        let stream = PagesConverterTests.makeIWAStream(runs: ["Wrapped body"])
        let entries = [("Document.pages/Index/Document.iwa", PagesConverterTests.snappyFrame(stream))]
        let wrapped = PagesConverterTests.makeZip(entries)
        let result = try await PicoDocsEngine.convert(data: wrapped, filename: "Document.pages")
        #expect(result.markdown().contains("Wrapped body"))

        let mixed = PagesConverterTests.makeZip(entries + [("Other/metadata.txt", [])])
        await #expect(throws: PicoDocsError.documentTypeNotSupported) {
            _ = try await PicoDocsEngine.convert(data: mixed, filename: "Document.pages")
        }
    }

    @Test("Readability recovers articles inside unlikely wrappers", arguments: [
        ("aclu.html", "I don't use Facebook. I'm not technophobic", "This is the website of the American Civil Liberties Union"),
        ("medicalnewstoday.html", "Many of us have noticed that we seem to get our best ideas", "This page was printed from"),
    ])
    func readabilityRetries(_ fixture: String, articleText: String, boilerplate: String) async throws {
        let data = try Fixture.corpusData("readability/\(fixture)")
        let markdown = try await PicoDocsEngine.export(data: data, filename: fixture, to: .markdown)
        #expect(markdown.contains(articleText))
        #expect(!markdown.contains(boilerplate))

        let readability = await Readability(htmlString: String(decoding: data, as: UTF8.self))
        let result = try await readability.parse()
        #expect(result.textContent.contains(articleText))
        #expect(!result.textContent.contains(boilerplate))
    }

    private static func markdown(_ path: String) async throws -> String {
        let data = try Fixture.corpusData(path)
        let result = try await PicoDocsEngine.convert(data: data, filename: (path as NSString).lastPathComponent)
        return result.markdown()
    }
}
