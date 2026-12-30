import Foundation
import Testing

@testable import PicoDocs

struct EditPlanTests {
  typealias A = Authoring
  @Test func deck() throws {
    let source = try A.pptx(.init([.init("First"), .init("Second")]))
    let json = Data(
      #"{"version":1,"format":"pptx","steps":[{"duplicate":{"slide":1}},{"notes":{"slide":2,"text":"新規"}},{"move":{"slide":2,"to":3}}]}"#
        .utf8)
    let result = try A.execute(planJSON: json, on: source, format: .pptx)
    #expect(
      try PowerPointTextEditor().textRuns(in: result).map(\.text) == ["First", "Second", "First"])
    #expect(
      try AuthoringParts(result).files.contains {
        $0.key.contains("notesSlides/")
          && String(decoding: $0.value, as: UTF8.self).contains("新規")
      })
    #expect(throws: A.Failure.self) { try A.execute(planJSON: json, on: source, format: .docx) }
  }
  @Test func report() throws {
    let original = try A.docx(.init([.paragraph("Draft")]))
    let plan = try A.EditPlan(
      format: .docx,
      steps: [
        .docx(.insertAfter(paragraph: 1, expected: "Draft", text: "東京")),
        .docx(.paragraph(number: 2, expected: "東京", text: "Done")),
      ])
    #expect(try A.validate(plan, on: original, format: .docx) > 0)
    let output = try A.execute(planJSON: JSONEncoder().encode(plan), on: original, format: .docx)
    #expect(try AuthoringTests.part(output, "word/document.xml").contains(">Done<"))
    #expect(try A.inspectOffice(original, format: .docx).targets.count == 1)
  }
  @Test func staleStep() throws {
    let data = Data("A".utf8)
    let plan = try A.EditPlan(
      format: .txt,
      steps: [
        .text(format: .txt, change: .append("B")),
        .text(format: .txt, change: .replace(find: "Z", with: "W")),
      ])
    do {
      _ = try A.execute(plan, on: data, format: .txt)
      Issue.record("Accepted stale edit")
    } catch let e as A.StepFailure { #expect(e.step == 2) }
    #expect(data == Data("A".utf8))
    #expect(throws: A.Failure.self) { try A.EditPlan(format: .xlsx, steps: plan.steps) }
    #expect(throws: A.Failure.self) {
      try A.EditPlan(format: .txt, steps: Array(repeating: plan.steps[0], count: 17))
    }
  }
  @Test func grids() throws {
    let source = try A.xlsx(.init([.init("Data", rows: [[.number(1)], [.number(2)]])]))
    let plan = try A.EditPlan(
      format: .xlsx,
      steps: [
        .grid(sheet: "Data", change: .insertRow(2, [.number(10)])),
        .formulas([
          .init(sheet: "Data", cell: "A2", expected: .number(10), value: .formula("A1+A3"))
        ]),
      ])
    let result = try A.execute(planJSON: JSONEncoder().encode(plan), on: source, format: .xlsx)
    #expect(try A.formulaTargets(in: result)[1].cached == 3)
  }
  @Test(arguments: [
    #"{"version":2,"format":"txt","steps":[]}"#,
    #"{"version":1,"format":"txt","steps":[{"append":{"_0":"abc"},"oops":{}}]}"#,
    #"{"version":1,"format":"txt","steps":[]}"#,
  ])
  func bad(_ json: String) {
    #expect(throws: A.Failure.self) {
      try A.execute(planJSON: Data(json.utf8), on: Data(), format: .txt)
    }
  }
}
extension EditPlanTests {
  @Test func context() throws {
    let deck = try A.pptx(.init([.init("Plan", notes: "Speaker")]))
    let page = try A.editContext(in: deck, format: .pptx, slide: 1)
    #expect(page.slides == 1 && page.hasNotes == true && page.pictures == 0)
    let csv = Data("A,B".utf8)
    #expect(try A.inspectForPlan(csv, format: .csv).targets.isEmpty)
    let step = try #require(A.editContext(in: csv, format: .csv).example)
    let json = #"{"version":1,"format":"csv","steps":["# + step + "]}"
    #expect(try A.execute(planJSON: Data(json.utf8), on: csv, format: .csv) == Data("B,B".utf8))
    #if canImport(PDFKit)
      let pdf = try A.pdf(document: .init([.paragraph("Page")]))
      let plan = try A.EditPlan(
        format: .pdf, steps: [.pdf(.duplicate(page: 1)), .pdf(.rotate(page: 2, clockwise: 90))])
      #expect(
        try A.editContext(in: A.execute(plan, on: pdf, format: .pdf), format: .pdf).pages == 2)
    #endif
  }
}
extension EditPlanTests {
  @Test func missingRelationships() throws {
    var parts = try AuthoringParts(A.pptx(.init([.init("No notes")])))
    parts.files.removeValue(forKey: "ppt/slides/_rels/slide1.xml.rels")
    #expect(try A.editContext(in: parts.data(), format: .pptx, slide: 1).hasNotes == false)
  }
  @Test(arguments: ["missing", "same"]) func staleWord(_ find: String) throws {
    let source = try A.docx(.init([.paragraph("same same")]))
    let plan = try A.EditPlan(format: .docx, steps: [.docx(.replace(find: find, with: "New"))])
    do {
      _ = try A.execute(plan, on: source, format: .docx)
      Issue.record("Unexpected match")
    } catch let failure as A.StepFailure { #expect(failure.code == .stale) }
  }
  @Test(arguments: [A.Format.csv, .tsv]) func bom(_ format: A.Format) throws {
    let bytes = Data([0xef, 0xbb, 0xbf]) + Data(#""A""#.utf8)
    #expect(try A.inspectForPlan(bytes, format: format).format == format)
  }
}

extension EditPlanTests {
  @Test func discoverableSteps() throws {
    for capability in A.capabilities {
      let format = capability.format
      let examples = try A.EditPlan.examples(for: format)
      if !([A.Format.docx, .pptx, .xlsx, .pdf] + A.EditPlan.textFormats).contains(format) {
        #expect(examples.isEmpty)
        continue
      }
      var names = Set<String>()
      for example in examples {
        let data = Data(example.utf8)
        let item = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let name = try #require(item.keys.first)
        names.insert(name)
        let json = #"{"version":1,"format":"\#(format.rawValue)","steps":[\#(example)]}"#
        let decoded = try JSONDecoder().decode(A.EditPlan.self, from: Data(json.utf8))
        #expect(decoded.steps.count == 1)
      }
      let expected = format == .xlsx ? ["grid", "office", "formulas"] : capability.edit.filter { $0 != "office" }
      #expect(names == Set(expected))
      #expect(try JSONEncoder().encode(examples).count < 2048)
    }
  }

  @Test func examplesRespectWorkbookCaches() throws {
    let sheet = A.Sheet("Data", rows: [[.text("Item"), .text("Cost"), .text("Total")],
                                      [.text("A"), .number(1), .calculated("B2*2")]])
    let data = try A.xlsx(.init([sheet]))
    let context = try A.editContext(in: data, format: .xlsx)
    let examples = try #require(context.stepExamples)
    #expect(!examples.contains { $0.contains("worksheetText") })
    let update = try #require(examples.first { $0.contains(#""number""#) && $0.contains(#""office""#) })
    let json = #"{"version":1,"format":"xlsx","steps":[\#(update)]}"#
    let revised = try A.execute(planJSON: Data(json.utf8), on: data, format: .xlsx)
    #expect(try A.worksheetTargets(in: revised).0.last?.cached == 4)
  }
}
