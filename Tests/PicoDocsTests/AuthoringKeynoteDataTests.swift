import Foundation
import Testing

@testable import PicoDocs

struct AuthoringKeynoteDataTests {
  @Test func nativeData() throws {
    let deck = Authoring.Presentation([
      .init("Table", rows: [["A", "B"], ["Alpha", "Beta"]]),
      .init("Chart", plot: .init("Price", labels: ["Alpha", "Beta"], values: [5, 6])),
    ])
    let data = try Authoring.keyx(deck)
    let change = Authoring.Edit.keyx(
      .cell(slide: 1, table: 1, row: 2, column: 1, expected: "Alpha", value: "東京"))
    let updated = try Authoring.apply(change, to: data)
    let json = try AuthoringTests.part(updated, "main.json")
    #expect(json.contains("com.apple.apps.content-language.table.cell"))
    #expect(json.contains("com.apple.apps.content-language.column-chart"))
    #expect(
      json.contains(
        #""type_identifier":"com.apple.apps.content-language.canvas-object","version":"1.2""#))
    #expect(json.contains(#""value":"東京""#))
    #expect(json.contains(#""row_labels":["Alpha","Beta"]"#))
    #expect(throws: (any Error).self) { try Authoring.apply(change, to: updated) }
  }
}
