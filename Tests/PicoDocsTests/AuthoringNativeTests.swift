import Foundation
import Testing

@testable import PicoDocs

struct AuthoringNativeTests {
  typealias A = Authoring

  @Test func pagesRebasesLaterRuns() async throws {
    let source = try Fixture.data("sample", "pages")
    let old = "Representative Import Fixture"
    let new = "Résumé 東京 🚀"
    let before = try await PicoDocsEngine.convert(data: source, filename: "input.pages").markdown()
    let request = A.Request(
      .pages,
      .nativeTemplate(
        .init(
          asset: "base",
          changes: [
            .pages(find: old, replacement: new)
          ])))
    let output = try A.create(json: JSONEncoder().encode(request), assets: ["base": .init(source)])
    let after = try await PicoDocsEngine.convert(data: output, filename: "out.pages").markdown()
    #expect(before.contains(old))
    #expect(after == before.replacingOccurrences(of: old, with: new))
    let restored = try A.apply(.native([.pages(find: new, replacement: old)]), to: output)
    let path = "Index/Document.iwa"
    #expect(
      try IWAEditingPackage(restored).stream(at: path) == IWAEditingPackage(source).stream(at: path)
    )
  }

  @Test func keynoteUnicodeAndStaleInput() throws {
    let source = try Fixture.data("sample", "key")
    let op = A.NativeEdit.keynote(
      slideID: 3_586_600, drawableID: 3_586_597, expected: "The problem",
      replacement: "ご提案 🍵")
    let result = try A.create(
      .init(.key, .nativeTemplate(.init(asset: "base", changes: [op]))),
      assets: ["base": .init(source)])
    let labels = try KeynoteTextEditor(experimentalUnicode: true).textObjects(in: result)
    #expect(labels.contains { $0.drawableID == 3_586_597 && $0.text == "ご提案 🍵" })
    #expect(throws: (any Error).self) { try A.apply(.native([op]), to: result) }
    #expect(throws: (any Error).self) {
      try A.create(
        .init(.pages, .nativeTemplate(.init(asset: "base", changes: [op]))),
        assets: ["base": .init(source)])
    }
  }

  @Test func namedNumbersTable() throws {
    let source = try Fixture.data("numbers-editor-formatted-stations", "numbers")
    let edits: [A.NativeEdit] = [
      .numbers(
        sheet: "Stations", table: "Forecast", row: 2, column: 1, expected: .text("North"),
        value: .text("Québec")),
      .numbers(
        sheet: "Stations", table: "Forecast", row: 2, column: 2, expected: .number(12.25),
        value: .number(18.75)),
    ]
    let output = try A.apply(.native(edits), to: source)
    let editor = NumbersCellEditor()
    let table = try #require(try editor.tables(in: output).first { $0.name == "Forecast" })
    let value = try editor.value(
      at: .init(sheetID: table.sheetID, modelID: table.modelID, row: 2, column: 1), in: output)
    #expect(value == .text("Québec"))
    #expect(
      try editor.value(
        at: .init(sheetID: table.sheetID, modelID: table.modelID, row: 2, column: 2), in: output)
        == .number(18.75))
    #expect(throws: (any Error).self) { try A.apply(.native(edits + edits), to: source) }
    #expect(throws: (any Error).self) {
      try A.apply(.native(edits + [.pages(find: "x", replacement: "y")]), to: source)
    }
  }
}
