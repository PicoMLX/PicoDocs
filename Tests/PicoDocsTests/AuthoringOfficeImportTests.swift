import Foundation
import Testing
@testable import PicoDocs

struct AuthoringOfficeImportTests {
    @Test func inlineListMarkdown() throws {
        let input = "- [Report](https://example.org)\n- \\*literal\\*"
        let result = try Authoring.docx(.init(markdown: input))
        #expect(try AuthoringTests.part(result, "word/_rels/document.xml.rels").contains("example.org"))
        #expect(try WordEditor().editableText(result).contains("*literal*"))
    }

    @Test func multilineCells() throws {
        let input = "| first<br>second | `<br>` |\n| --- | --- |"
        let result = try Authoring.xlsx(.init(markdown: input))
        let xml = try AuthoringParts(result).xml("xl/worksheets/sheet1.xml")
        #expect(try xml.all("t").map(\.text) == ["first\nsecond", "<br>"])
    }

    @Test func appendedWhitespace() throws {
        let original = try Authoring.docx(.init([.paragraph("Body")]))
        let result = try Authoring.editWord(.append("A\r\nB\tC & D\rE\n"), in: original)
        let xml = try AuthoringParts(result).xml("word/document.xml")
        #expect(try xml.all("w:br").count == 3)
        #expect(try xml.all("w:tab").count == 1)
        #expect(try xml.all("w:t").map(\.text).contains("C & D"))
    }
}
