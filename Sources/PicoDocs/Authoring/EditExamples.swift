import Foundation

extension Authoring.EditPlan {
  /// Illustrative single steps for a local model. Replace positions, expected values
  /// and asset names from the current inspection. No file contents are interpolated.
  public static func examples(for format: Authoring.Format, includeWorksheetText: Bool = true) throws -> [String] {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    func steps<T: Encodable>(_ examples: [T]) throws -> [String] {
      try examples.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
    }
    switch format {
    case .docx:
      let word: [Authoring.WordEdit] = [
        .insertAfter(paragraph: 1, expected: "Draft", text: "Next"),
        .richParagraph(paragraph: 1, expected: "A", runs: [.init("B", bold: true)]),
        .comment(paragraph: 1, expected: "A", author: "Me", text: "Check"),
        .footnote(paragraph: 1, expected: "A", text: "Source"),
        .revision(paragraph: 1, expected: "A", author: "Me", text: "B"),
        .contents(title: "Contents"),
        .style(paragraph: 1, expected: "Draft", style: "Heading1"),
        .header(expected: "Draft", text: "Final"), .footer(expected: "Draft", text: "Final"),
        .replace(find: "Draft", with: "Final"), .append("Next"),
        .paragraph(number: 1, expected: "Draft", text: "Final"),
        .removeParagraph(number: 1, expected: "Draft"),
        .cell(table: 1, row: 2, column: 1, expected: "A", text: "B"),
        .insertRow(table: 1, after: 2, expected: ["A", "1"], values: ["B", "2"]),
        .removeRow(table: 1, row: 2, expected: ["A", "1"]),
        .picture(afterParagraph: 1, expected: "Draft", asset: "logo", width: 120),
        .replacePicture(paragraph: 1, expectedID: "rId5", asset: "logo"),
        .removePicture(paragraph: 1, expectedID: "rId5"),
      ]
      return try steps(word)
    case .pptx:
      let slides: [Authoring.SlideEdit] = [
        .notes(slide: 1, text: "Discuss costs"),
        .replace(slide: 1, shape: 2, paragraph: 1, find: "Draft", with: "Final"),
        .move(slide: 1, to: 2), .duplicate(slide: 1), .remove(slide: 2),
        .append(.init("Next steps", body: "Approve the budget")),
        .picture(slide: 1, image: .init("logo", frame: .init(720, 160, 120, 90))),
        .replacePicture(slide: 1, number: 1, asset: "logo"),
        .cell(slide: 1, table: 1, row: 2, column: 1, expected: "A", value: "B"),
        .masterFooter(expected: "Draft", text: "Final"),
        .design(slide: 1, shape: 2, expected: "Title", style: .init(size: 30, color: "162E51")),
        .background(slide: 1, color: "FFFFFF"),
        .seriesValue(slide: 1, series: 2, point: 1, expected: 10, value: 12),
        .chartValue(slide: 1, point: 1, expected: 10, value: 12),
      ]
      return try steps(slides)
    case .xlsx:
      var workbook: [Authoring.Edit] = [
        .office(target: .number(sheet: "Data", cell: "B2", expected: 1), value: .number(2)),
        .grid(sheet: "Data", change: .removeRow(2)),
        .grid(sheet: "Data", change: .insertRow(2, [.text("A"), .number(1)])),
        .grid(sheet: "Data", change: .insertColumn(2, [.text("Units"), .number(2)])),
        .grid(sheet: "Data", change: .removeColumn(2)),
        .formulas([.init(sheet: "Data", cell: "C2", expected: .number(0), value: .formula("B2*2"))]),
      ]
      if includeWorksheetText {
        workbook.insert(
          .office(target: .worksheetText(sheet: "Data", cell: "A1", expected: "Draft"),
                  value: .text("Approved")), at: 0)
      }
      return try steps(workbook)
    case .pdf:
      #if canImport(PDFKit)
        let pdf: [Authoring.PDFEdit] = [
          .rotate(page: 1, clockwise: 90), .move(page: 1, to: 2), .remove(page: 2),
          .duplicate(page: 1), .insert(asset: "appendix", at: 2), .note(page: 1, text: "Review"),
        ]
        return try steps(pdf)
      #else
        return []
      #endif
    case .csv, .tsv:
      let cells: [Authoring.TextChange] = [
        .cell(row: 1, column: 1, expected: "A", value: "B"),
        .append(format == .csv ? "B,2" : "B\t2"),
      ]
      return try steps(cells)
    default:
      guard textFormats.contains(format) else { return [] }
      let text: [Authoring.TextChange] = [
        .replace(find: "Draft", with: "Approved"),
        .append([.xml, .json].contains(format) ? "\n" : "\nNext"),
      ]
      return try steps(text)
    }
  }
}
