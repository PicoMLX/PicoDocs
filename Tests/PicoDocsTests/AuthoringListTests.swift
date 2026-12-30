import Foundation
import Testing

@testable import PicoDocs

struct AuthoringListTests {
  typealias A = Authoring

  @Test func nestedWordBullets() throws {
    let data = try A.docx(.init(markdown: "1. Parent\n   - Child\n2. Next"))
    let xml = try AuthoringTests.part(data, "word/document.xml")
    let child = try #require(xml.components(separatedBy: "</w:p>").first { $0.contains(">Child<") })
    #expect(child.contains(#"<w:ilvl w:val="1"/>"#))
    #expect(child.contains(#"<w:numId w:val="1"/>"#))
  }

  @Test func mixedListRoundTrip() throws {
    let markdown = """
      5. Parent
         - Child
           8. Detail
           3. Restart
           Child continuation
         - Sibling
         - Last child
         2. Other child
      """
    // Use a parent continuation and an explicit restart in the outer list too.
    let input = markdown + "\n   Parent continuation\n6. Next\n1. Reset"
    let original = try A.Document(markdown: input)
    let model = try JSONDecoder().decode(A.Document.self, from: JSONEncoder().encode(original))
    let file = try A.docx(model)
    let xml = try AuthoringTests.part(file, "word/document.xml")
    let paragraphs = xml.components(separatedBy: "</w:p>")
    func paragraph(_ text: String, level: Int) throws -> String {
      let p = try #require(paragraphs.first { $0.contains(">\(text)<") })
      #expect(p.contains(#"<w:ilvl w:val="\#(level)"/>"#))
      return p
    }
    let parent = try paragraph("Parent", level: 0)
    let next = try paragraph("Next", level: 0)
    #expect(parent.contains(#"<w:numId w:val="2"/>"#))
    #expect(next.contains(#"<w:numId w:val="2"/>"#))
    #expect(try paragraph("Child", level: 1).contains(#"<w:numId w:val="1"/>"#))
    #expect(try paragraph("Child continuation", level: 1).contains("PicoListContinuation"))
    #expect(try paragraph("Parent continuation", level: 0).contains("PicoListContinuation"))
    _ = try paragraph("Detail", level: 2)
    _ = try paragraph("Restart", level: 2)
    let numbering = try AuthoringTests.part(file, "word/numbering.xml")
    for number in [5, 8, 3, 2, 1] {
      #expect(numbering.contains(#"<w:startOverride w:val="\#(number)"/>"#))
    }
  }

  @Test func rejectInvalidLists() throws {
    var items = [A.ListItem("Last")]
    for _ in 1...9 { items = [.init("Parent", following: [.children(items)])] }
    for invalid in [
      items, [], [.init("Bullet"), .init("Number", number: 4)], [.init("Bad", number: -1)],
    ] {
      #expect(throws: A.Failure.self) { try A.docx(.init([.nestedList(invalid)])) }
    }
  }
}
