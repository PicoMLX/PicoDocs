import Foundation
import Testing

@testable import PicoDocs

struct ChartKindTests {
  typealias A = Authoring
  @Test(arguments: [A.Chart.Kind.bar, .line, .column]) func charts(_ kind: A.Chart.Kind) throws {
    let chart = A.Chart("Units", additionalValues: [3], kind: kind)
    let rows: [[A.Cell]] = [
      [.text("Market"), .text("Actual"), .text("Target")],
      [.text("Tokyo"), .number(5), .number(8)], [.text("Oslo"), .number(18), .number(21)],
    ]
    let source = try A.xlsx(.init([.init("Sales", rows: rows, table: true, chart: chart)]))
    let result = try A.apply(
      .grid(sheet: "Sales", change: .insertRow(3, [.text("Paris"), .number(10), .number(15)])),
      to: source)
    let xml = try AuthoringParts(result).xml("xl/charts/chart1.xml")
    #expect(xml.all("c:ser").count == 2)
    #expect(
      xml.all("c:numCache").map { xml.all("c:v", in: $0).compactMap { Double($0.text) } } == [
        [5, 10, 18], [8, 15, 21],
      ])
    if kind == .line {
      #expect(xml.all("c:lineChart").count == 1 && xml.all("c:barDir").isEmpty)
      #expect(xml.all("c:marker").count == 2)
    } else {
      #expect(try xml.one("c:barDir").attributes["val"] == (kind == .bar ? "bar" : "col"))
    }
    if let path = ProcessInfo.processInfo.environment["PICODOCS_SAMPLE_DIRECTORY"] {
      try result.write(
        to: URL(fileURLWithPath: path).appendingPathComponent("Targets-" + kind.rawValue + ".xlsx"))
    }
  }
}
