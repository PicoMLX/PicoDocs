import Foundation
import Testing

@testable import PicoDocs

struct AuthoringWordMediaTests {
  typealias A = Authoring
  let models = [
    ["Machine model", "Initial price", "Yearly service", "Three-year cost"],
    ["Compact", "$640", "$90", "$910"],
  ]
  let other = ["Pro", "$920", "$140", "$1,340"]
  func report() throws -> Data {
    let document = A.Document(
      [
        .heading("Office coffee machine"), .paragraph("Choose **Compact** for the shared kitchen."),
        .heading("Three-year ownership cost", level: 2), .table(models),
        .paragraph(
          "The quoted prices exclude consumables. Confirm service response times before signing."),
      ], header: "FACILITIES    /    PROCUREMENT", footer: "Planning estimates in USD",
      pageNumbers: true, theme: .coast, wordTableStyle: .init(columnWeights: [4, 3, 3, 3]))
    return try A.docx(document)
  }
  @Test func rows() throws {
    let original = try report()
    let edit = A.WordEdit.insertRow(table: 1, after: 2, expected: models[1], values: other)
    let added = try A.editWord(edit, in: original)
    let xml = try AuthoringParts(added).xml("word/document.xml")
    #expect(xml.all("w:tr").count == 3)
    #expect(xml.all("w:tblHeader").count == 1)
    #expect(xml.all("w:gridCol").first?.attributes["w:w"] == "2880")
    #expect(xml.all("w:shd").count == 4)
    #expect(throws: A.Failure.self) {
      try A.editWord(.removeRow(table: 1, row: 3, expected: models[1]), in: added)
    }
    #expect(try AuthoringTests.part(added, "word/styles.xml").contains("band1Horz"))
    let result = try A.editWord(.removeRow(table: 1, row: 3, expected: other), in: added)
    #expect(
      try AuthoringTests.part(result, "word/document.xml")
        == AuthoringTests.part(original, "word/document.xml"))
    #expect(throws: A.Failure.self) {
      try A.docx(.init([.table(models)], wordTableStyle: .init(columnWeights: [0])))
    }
  }
  @Test func images() throws {
    let assets: A.Assets = [
      "old": .init(AuthoringTests.png, alt: "Original"),
      "new": .init(AuthoringTests.png, alt: "Crème & 茶"),
    ]
    let original = try A.docx(.init([.image("old"), .image("old")]), assets: assets)
    let images = try A.wordPictures(in: original)
    try #require(images.count == 2)
    #expect(images[0].id == images[1].id)
    let edit = A.Edit.docx(.replacePicture(paragraph: 2, expectedID: images[1].id, asset: "new"))
    let changed = try A.apply(
      JSONDecoder().decode(A.Edit.self, from: JSONEncoder().encode(edit)), to: original,
      assets: assets)
    let updated = try A.wordPictures(in: changed)
    try #require(updated.count == 2)
    #expect(updated[0].id == images[0].id && updated[1].id != images[1].id)
    #expect(updated[0].alt == "Original" && updated[1].alt == "Crème & 茶")
    #expect(throws: A.Failure.self) { try A.apply(edit, to: changed, assets: assets) }
    let removed = try A.editWord(
      .removePicture(paragraph: 2, expectedID: updated[1].id), in: changed)
    #expect(try A.wordPictures(in: removed).count == 1)
  }
  @Test func wordSample() throws {
    #if os(macOS)
      let image = try AuthoringExample().illustration(wide: true)
    #else
      let image = AuthoringTests.png
    #endif
    let original = try report()
    let insert = A.WordEdit.picture(
      afterParagraph: 2, expected: "Choose Compact for the shared kitchen.", asset: "beans",
      width: 360)
    let picture = try A.editWord(
      insert, in: original, assets: ["beans": .init(image, alt: "Coffee supplies")])
    #expect(try A.wordPictures(in: picture).first?.paragraph == 3)
    let final = try A.editWord(
      .insertRow(table: 1, after: 2, expected: models[1], values: other), in: picture)
    #expect(try A.wordTargets(in: final).contains { $0.text == "$1,340" })
    #if os(macOS)
      if let folder = ProcessInfo.processInfo.environment["PICODOCS_OFFICE_EXAMPLES"] {
        try final.write(to: URL(fileURLWithPath: folder).appendingPathComponent("Report.docx"))
      }
    #endif
  }
}
