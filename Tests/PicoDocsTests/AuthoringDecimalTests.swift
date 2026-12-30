import Foundation
import Testing

@testable import PicoDocs

struct AuthoringDecimalTests {
  @Test func fractionsRemainExactInNativeCells() throws {
    let inputs: [Double] = [19.99, 3.14, -19.99, 0.1, 1e-8, 0]
    let rows = inputs.map { [Authoring.Cell.number($0)] }
    let data = try Authoring.numbers(.init([.init("Prices", rows: rows)]))
    let editor = NumbersCellEditor()
    let table = try #require(try editor.tables(in: data).first)
    for (i, literal) in ["19.99", "3.14", "-19.99", "0.1", "0.00000001", "0"].enumerated() {
      let address = NumbersCellEditor.Address(
        sheetID: table.sheetID, modelID: table.modelID, row: i + 1, column: 1)
      let expected = try #require(
        Decimal(string: literal, locale: Locale(identifier: "en_US_POSIX")))
      #expect(try editor.value(at: address, in: data) == .number(expected))
    }
  }

  @Test func rejectUnrepresentableNumbers() throws {
    for value in [
      Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, .leastNonzeroMagnitude,
    ] {
      #expect(throws: Authoring.Failure.self) {
        try Authoring.numbers(.init([.init("Prices", rows: [[.number(value)]])]))
      }
    }
  }
}
