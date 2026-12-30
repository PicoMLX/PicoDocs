import Foundation
import Testing

@testable import PicoDocs

struct SlideDesignTests {
  typealias A = Authoring
  @Test func styleAndPosition() throws {
    let data = try A.pptx(.init([.init("Über")]), master: .init("North"))
    let id = try #require(PowerPointTextEditor().textRuns(in: data).first?.shapeID)
    let style = A.SlideStyle(
      frame: .init(40, 40, 400, 70), size: 27, color: "123456", font: "Georgia", fill: "ABCDEF",
      bold: false)
    let edit = A.SlideEdit.design(slide: 1, shape: id, expected: "Über", style: style)
    let plan = try A.EditPlan(
      format: .pptx, steps: [.pptx(edit), .pptx(.background(slide: 1, color: "DDEEFF"))])
    let output = try A.execute(plan, on: data, format: .pptx)
    let xml = try AuthoringTests.part(output, "ppt/slides/slide1.xml")
    for value in ["123456", "ABCDEF", "Georgia", "DDEEFF", "2700", "508000", "Über"] {
      #expect(xml.contains(value))
    }
    #expect(
      try AuthoringTests.part(data, "ppt/theme/theme1.xml")
        == AuthoringTests.part(output, "ppt/theme/theme1.xml"))
    #expect(throws: A.Failure.self) {
      try A.apply(.pptx(.design(slide: 1, shape: id, expected: "old", style: style)), to: data)
    }
  }
  @Test func series() throws {
    let plot = A.Plot(
      "Totals", labels: ["A", "B"], values: [1, 2], firstSeries: "Plan",
      additional: [.init("Actual", values: [3, 4])])
    let data = try A.pptx(.init([.init("Sales", plot: plot)]))
    let change = A.Edit.pptx(.seriesValue(slide: 1, series: 2, point: 1, expected: 3, value: 15))
    let output = try A.apply(change, to: data)
    let xml = try AuthoringTests.part(output, "ppt/charts/chart1.xml")
    #expect(xml.contains("Actual") && xml.contains("<c:v>15.0</c:v>"))
    let book = try #require(AuthoringParts(output).files["ppt/embeddings/data1.xlsx"])
    #expect(try A.formulaTargets(in: book).first { $0.cell == "C2" }?.cached == 15)
    #expect(throws: A.Failure.self) { try A.apply(change, to: output) }
    #expect(throws: A.Failure.self) {
      try A.apply(.pptx(.chartValue(slide: 1, point: 1, expected: 1, value: 4)), to: data)
    }
  }
}

extension SlideDesignTests {
  @Test func singleSeriesLabelSurvivesEdits() throws {
    let plot = A.Plot(
      "Sales", labels: ["North", "South"], values: [1, 2], firstSeries: "Actual revenue")
    let data = try A.pptx(.init([.init("Sales", plot: plot)]))
    let first = try A.apply(
      .pptx(.seriesValue(slide: 1, series: 1, point: 1, expected: 1, value: 3)), to: data)
    let last = try A.apply(.pptx(.chartValue(slide: 1, point: 2, expected: 2, value: 5)), to: first)
    for deck in [data, first, last] {
      let parts = try AuthoringParts(deck)
      let path = "ppt/charts/chart1.xml"
      let xml = try PartXML(#require(parts.files[path]), textElements: ["v", "f"])
      let label = try xml.one("c:tx", in: xml.one("c:ser"))
      #expect(try xml.one("c:f", in: label).text == "'Series'!$B$1")
      #expect(try xml.one("c:v", in: label).text == "Actual revenue")
    }
    let book = try #require(AuthoringParts(last).files["ppt/embeddings/data1.xlsx"])
    #expect(try A.formulaTargets(in: book).compactMap(\.cached) == [3, 5])
    let unnamed = try A.pptx(
      .init([.init("Sales", plot: .init("Sales", labels: ["North"], values: [1]))]))
    let xml = try AuthoringParts(unnamed).xml("ppt/charts/chart1.xml")
    #expect(try xml.all("c:tx", in: xml.one("c:ser")).isEmpty)
  }
}
