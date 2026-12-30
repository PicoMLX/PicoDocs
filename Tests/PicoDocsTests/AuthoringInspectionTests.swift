import Foundation
import Testing

@testable import PicoDocs

struct AuthoringInspectionTests {
  typealias A = Authoring

  @Test func discoverInspection() throws {
    let data = try JSONEncoder().encode(A.capabilities)
    let formats = try JSONDecoder().decode([A.Capability].self, from: data)
    #expect(formats.filter { $0.inspect != nil }.map(\.format) == [.docx, .xlsx, .pptx])
    #expect(formats.first { $0.format == .docx }?.inspect == ["paragraph", "tableCell", "picture"])
    #expect(formats.first { $0.format == .xlsx }?.inspect == ["number", "formula", "worksheetText"])
    #expect(formats.first { $0.format == .pptx }?.inspect == ["slideText"])
    #expect(formats.allSatisfy { $0.edit.contains("office") == ($0.inspect != nil) })
  }

  @Test func wordRoundTrip() throws {
    let source = try A.docx(
      .init([.paragraph("Draft"), .paragraph("Draft"), .table([["Name"], ["東京"]])]))
    let page = try A.inspectOffice(source, format: .docx, offset: 1, limit: 1)
    #expect(page.nextOffset == 2)
    let edit = Data(
      #"{"office":{"target":{"paragraph":{"number":2,"expected":"Draft"}},"value":{"text":"Approved"}}}"#
        .utf8)
    let revised = try A.apply(json: edit, to: source, format: .docx)
    #expect(try A.wordTargets(in: revised).map(\.text) == ["Draft", "Approved", "Name", "東京"])
    #expect(throws: A.Failure.self) { try A.apply(json: edit, to: revised, format: .docx) }
    let cells = try A.inspectOffice(revised, format: .docx, offset: try #require(page.nextOffset))
    #expect(cells.nextOffset == nil)
    let request = A.Edit.office(target: try #require(cells.targets.last), value: .text("大阪"))
    let final = try A.apply(json: JSONEncoder().encode(request), to: revised, format: .docx)
    #expect(try A.wordTargets(in: final).last?.text == "大阪")
  }

  @Test func picturesUseOnlySuppliedAssets() throws {
    let doc = try A.docx(
      .init([.image("old")]), assets: ["old": .init(AuthoringTests.png, alt: "Old")])
    let target = try #require(A.inspectOffice(doc, format: .docx).targets.first)
    let json = try JSONEncoder().encode(A.Edit.office(target: target, value: .asset("new")))
    #expect(throws: A.Failure.self) { try A.apply(json: json, to: doc, format: .docx) }
    let changed = try A.apply(
      json: json, to: doc, format: .docx, assets: ["new": .init(AuthoringTests.png, alt: "New")])
    #expect(try A.wordPictures(in: changed).first?.alt == "New")
    #expect(throws: A.Failure.self) { try A.apply(json: json, to: changed, format: .docx) }
  }

  @Test func runRetainsNativeIdentity() throws {
    let deck = try A.pptx(.init([.init("Update"), .init("Update")]))
    let page = try A.inspectOffice(deck, format: .pptx, offset: 1)
    let restored = try JSONDecoder().decode(A.OfficePage.self, from: JSONEncoder().encode(page))
    let run = try #require(restored.targets.first)
    let json = try JSONEncoder().encode(A.Edit.office(target: run, value: .text("Revised 🦊")))
    let result = try A.apply(json: json, to: deck, format: .pptx)
    #expect(try PowerPointTextEditor().textRuns(in: result).map(\.text) == ["Update", "Revised 🦊"])
    #expect(throws: A.Failure.self) { try A.apply(json: json, to: result, format: .pptx) }
    let moved = try A.apply(.pptx(.move(slide: 2, to: 1)), to: deck)
    #expect(throws: A.Failure.self) { try A.apply(json: json, to: moved, format: .pptx) }
  }

  @Test func spreadsheetRecomputesDependencies() throws {
    let source = try A.xlsx(
      .init([.init("Plan", rows: [[.text("Cost"), .number(10), .calculated("B1*2")]])]))
    let page = try A.inspectOffice(source, format: .xlsx)
    try #require(page.targets.count == 2)
    let json = try JSONEncoder().encode(A.Edit.office(target: page.targets[0], value: .number(12)))
    let revised = try A.apply(json: json, to: source, format: .xlsx)
    #expect(try A.formulaTargets(in: revised).last?.cached == 24)
    #expect(throws: A.Failure.self) { try A.apply(json: json, to: revised, format: .xlsx) }
    let current = try #require(A.inspectOffice(revised, format: .xlsx).targets.last)
    let edit = try JSONEncoder().encode(A.Edit.office(target: current, value: .formula("B1*3")))
    let final = try A.apply(json: edit, to: revised, format: .xlsx)
    #expect(try A.formulaTargets(in: final).last?.cached == 36)
    #expect(throws: A.Failure.self) {
      try A.apply(.office(target: current, value: .text("3")), to: revised)
    }
  }

  @Test func markdownTableEditsAreLiteralAndStaleSafe() throws {
    let source = try A.xlsx(.init(markdown: "| Model | Cost |\n| --- | --- |\n| Café | 20 |"))
    let page = try A.inspectOffice(source, format: .xlsx, offset: 2, limit: 1)
    let target = try #require(page.targets.first)
    guard case .worksheetText("Sheet1", "A2", "Café") = target else {
      Issue.record("Expected the first data cell")
      return
    }
    let json = try JSONEncoder().encode(A.Edit.office(target: target, value: .text("=東京")))
    let updated = try A.apply(json: json, to: source, format: .xlsx)
    let editor = XLSXCellEditor()
    #expect(try editor.value(at: .init(sheetName: "Sheet1", cell: "A2"), in: updated) == .text("=東京"))
    #expect(try editor.value(at: .init(sheetName: "Sheet1", cell: "B2"), in: updated) == .text("20"))
    #expect(throws: A.Failure.self) { try A.apply(json: json, to: updated, format: .xlsx) }
    #expect(page.nextOffset == 3)
  }

  @Test func tableHeadersAreExcludedEvenWithSuppliedTargets() throws {
    let source = try A.xlsx(.init([.init("Plan", rows: [[.text("Item")], [.text("A")]], table: true)]))
    #expect(try A.inspectOffice(source, format: .xlsx).targets.isEmpty)
    let target = A.OfficeTarget.worksheetText(sheet: "Plan", cell: "A1", expected: "Item")
    #expect(throws: A.Failure.self) {
      try A.apply(.office(target: target, value: .text("New")), to: source)
    }
  }

  @Test func boundedPagesMakeProgress() throws {
    let large = String(repeating: "😀", count: 10000)
    let doc = try A.docx(
      .init([.paragraph(large), .paragraph(large), .paragraph(large + large), .paragraph("End")]))
    let first = try A.inspectOffice(doc, format: .docx)
    #expect(try JSONEncoder().encode(first).count <= 65536)
    #expect(first.nextOffset == 1)
    let next = try A.inspectOffice(doc, format: .docx, offset: try #require(first.nextOffset))
    #expect(next.skipped == 1)
    #expect(next.targets.count == 2)
    #expect(next.nextOffset == nil)
    let skipped = try A.inspectOffice(doc, format: .docx, offset: 2, limit: 1)
    #expect(skipped.targets.isEmpty && skipped.skipped == 1 && skipped.nextOffset == 3)
    #expect(throws: A.Failure.self) { try A.inspectOffice(doc, format: .docx, offset: Int.max) }
    #expect(throws: A.Failure.self) { try A.inspectOffice(doc, format: .docx, limit: 0) }
  }

  @Test func rejectInvalidRequests() throws {
    let source = try A.docx(.init([.paragraph("First")]))
    let legacy = try JSONEncoder().encode(A.Edit.docx(.append("Second")))
    let changed = try A.apply(json: legacy, to: source, format: .docx)
    #expect(try A.wordTargets(in: changed).last?.text == "Second")
    #expect(throws: A.Failure.self) { try A.apply(json: legacy, to: source, format: .pptx) }
    #expect(throws: A.Failure.self) {
      try A.apply(json: Data(repeating: 0, count: 8_000_001), to: source, format: .docx)
    }
    #expect(throws: A.Failure.self) { try A.inspectOffice(source, format: .pdf) }
    #expect(throws: (any Error).self) { try A.inspectOffice(Data([0, 1]), format: .docx) }
    for raw in [
      "{}",
      #"{"office":{"target":{"paragraph":{"number":1,"expected":"First"}},"value":{"text":"Two","number":2}}}"#,
    ] {
      #expect(throws: A.Failure.self) {
        try A.apply(json: Data(raw.utf8), to: source, format: .docx)
      }
    }
  }

  @Test func concurrentRequests() async throws {
    try await withThrowingTaskGroup(of: Void.self) { group in
      for i in 1...8 {
        group.addTask {
          let doc = try A.docx(.init([.paragraph("Private \(i)")]))
          let target = try #require(A.inspectOffice(doc, format: .docx).targets.first)
          let updated = try A.apply(.office(target: target, value: .text("Revised \(i)")), to: doc)
          #expect(try A.wordTargets(in: updated).first?.text == "Revised \(i)")
        }
      }
      try await group.waitForAll()
    }
  }
}
