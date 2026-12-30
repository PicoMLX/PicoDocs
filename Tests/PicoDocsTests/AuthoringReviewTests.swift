import Foundation
import Testing
@testable import PicoDocs

struct AuthoringReviewTests {
    typealias A = Authoring

    @Test func fencedCodeIsLiteral() throws {
        let value = "**literal** [link](https://example.org)"
        let document = try A.Document(markdown: "~~~\n\(value)\n~~~")
        let data = try A.docx(document)
        #expect(try WordEditor().editableText(data).contains(value))
        #expect(try !AuthoringTests.part(data, "word/_rels/document.xml.rels").contains("example.org"))
    }

    @Test func headerWhitespace() throws {
        let labels = ["A B", "A\nB", "A\tB", "A\rB", "A\r\nB"]
        let sheet = A.Sheet("Test", rows: [labels.map(A.Cell.text), labels.map(A.Cell.text)], table: true)
        let parts = try AuthoringParts(A.xlsx(.init([sheet])))
        let columns = try parts.xml("xl/tables/table1.xml").all("tableColumn")
        #expect(columns.compactMap { $0.attributes["name"] } == labels)
        #expect(try parts.xml("xl/worksheets/sheet1.xml").all("t").map(\.text) == labels + labels)
    }

    @Test func listNumbersSurviveMarkdownAndJSON() async throws {
        let text = "5. Review\n6. Approve\n2. Restart\n3. Confirm"
        let model = try A.Document(markdown: text)
        let document = try JSONDecoder().decode(A.Document.self, from: JSONEncoder().encode(model))
        let data = try A.docx(document)
        let numbering = try AuthoringTests.part(data, "word/numbering.xml")
        #expect(numbering.contains(#"<w:startOverride w:val="5"/>"#))
        #expect(numbering.contains(#"<w:startOverride w:val="2"/>"#))
        let result = try await PicoDocsEngine.convert(data: data, filename: "List.docx")
        for item in text.split(separator: "\n") {
            #expect(result.markdown().contains(item))
        }
        #expect(throws: A.Failure.self) {
            try A.docx(.init([.list(["Missing"], ordered: true, numbers: [])]))
        }
    }

    @Test func largeWordAppend() throws {
        let source = try A.docx(.init([.paragraph("start")]))
        var parts = try AuthoringParts(source)
        let path = WordEditor.documentPath
        let xml = try AuthoringTests.part(source, path)
        // Keep both the part and the individual paragraphs representative.
        // Long inter-element whitespace can hit parser-specific lookahead limits.
        let text = String(repeating: "Word paragraph. ", count: 1024)
        let padding = String(repeating: "<w:p><w:r><w:t>" + text + "</w:t></w:r></w:p>", count: 1024)
        #expect(padding.utf8.count > 16 * 1024 * 1024)
        parts.files[path] = Data(xml.replacingOccurrences(of: "<w:body>", with: "<w:body>" + padding).utf8)
        let result = try A.editWord(.append("end"), in: parts.data())
        #expect(try AuthoringTests.part(result, path).hasSuffix("</w:body></w:document>"))
        #expect(try AuthoringTests.part(result, path).contains(">end</w:t>"))
    }
}
