import Foundation
import Testing

@testable import PicoDocs

struct WordReviewTests {
  typealias A = Authoring
  @Test func combined() throws {
    let data = try A.docx(.init(markdown: "# Overview\n\nLink\n\nBudget\n\nNote\n\nOld\n\nSecond"))
    let changes: [A.WordEdit] = [
      .richParagraph(
        paragraph: 2, expected: "Link",
        runs: [.init("Visit ", bold: true), .init("site", link: "https://example.org/?a=1&b=2")]),
      .comment(paragraph: 3, expected: "Budget", author: "A & B", text: "Check 東京"),
      .footnote(paragraph: 4, expected: "Note", text: "First"),
      .revision(paragraph: 5, expected: "Old", author: "Editor", text: "New"),
      .footnote(paragraph: 6, expected: "Second", text: "Next"),
      .contents(title: "Outline"),
    ]
    let plan = try A.EditPlan(format: .docx, steps: changes.map(A.Edit.docx))
    let result = try A.execute(plan, on: data, format: .docx)
    let parts = try AuthoringParts(result)
    let xml = try parts.xml("word/document.xml")
    #expect(xml.all("w:hyperlink").count == 2)
    #expect(try xml.one("w:ins").attributes["w:author"] == "Editor")
    #expect(try xml.one("w:delText").qualifiedName == "w:delText")
    let notes = try parts.xml("word/footnotes.xml")
    #expect(notes.all("w:footnote").count == 4)
    #expect(Set(xml.all("w:footnoteReference").compactMap { $0.attributes["w:id"] }).count == 2)
    #expect(try parts.xml("word/comments.xml").one("w:t").text == "Check 東京")
    #expect(
      try AuthoringTests.part(data, "word/styles.xml")
        == AuthoringTests.part(result, "word/styles.xml"))
  }
  @Test func guarded() throws {
    let data = try A.docx(.init([.paragraph("Draft")]))
    for edit in [
      A.WordEdit.richParagraph(
        paragraph: 1, expected: "Draft", runs: [.init("Bad", link: "file:///private/a")]),
      .comment(paragraph: 1, expected: "Old", author: "Me", text: "Review"),
      .contents(title: "Index"),
    ] {
      #expect(throws: A.Failure.self) { try A.editWord(edit, in: data) }
    }
  }
}

extension WordReviewTests {
  @Test func headingWithFootnoteStillAppearsInContents() throws {
    let original = try A.docx(.init(markdown: "# Market\n\n## Costs"))
    let noted = try A.editWord(.footnote(paragraph: 1, expected: "Market", text: "Source"), in: original)
    let output = try A.editWord(.contents(title: "Outline"), in: noted)
    let xml = try AuthoringParts(output).xml("word/document.xml")
    let labels = try xml.all("w:hyperlink").map { try xml.one("w:t", in: $0).text }
    #expect(labels == ["Market", "Costs"])
    #expect(xml.all("w:footnoteReference").count == 1)
  }
}
