import Foundation

extension Authoring {
  /// Experimental single-sheet native workbook. One tile holds a rectangular
  /// grid of plain strings, decimals, booleans and empty cells.
  public static func numbers(_ workbook: Workbook) throws -> Data {
    typealias W = NativeWriter
    guard workbook.sheets.count <= 1, workbook.theme == nil else {
      throw Failure.unsupported("Choose XLSX for multiple sheets or a custom theme")
    }
    let sheet = workbook.sheets.first ?? Sheet("Sheet 1", rows: [])
    try checkText(sheet.name, limit: 256)
    guard !sheet.name.isEmpty, sheet.name.rangeOfCharacter(from: .newlines) == nil,
      sheet.chart == nil, sheet.rules?.isEmpty != false, sheet.filter != true, sheet.frozenHeader != true,
      sheet.widths == nil, sheet.rowHeight == nil
    else {
      throw Failure.unsupported(
        "Supply a sheet name and literal rows. Use XLSX for chart, filter or layout options")
    }
    let rows = sheet.rows.isEmpty ? [[Cell.empty]] : sheet.rows
    let columns = rows[0].count
    guard rows.count <= 256, (1...64).contains(columns), rows.allSatisfy({ $0.count == columns })
    else {
      throw Failure.limit("Use a rectangular Numbers table with 1–64 columns and at most 256 rows")
    }
    var grid = NativeGrid()
    let tile = try grid.tile(rows)
    var writer = try W("Grid")
    try writer.update(W.document, type: 2, id: 904475) { bytes in
      try W.setting(bytes, [1: W.field(1, Array(sheet.name.utf8))])
    }
    let engine = "Index/CalculationEngine.iwa"
    try writer.update(engine, type: 6001, id: 904538) { bytes in
      try W.setting(
        bytes,
        [
          6: W.scalar(6, rows.count), 7: W.scalar(7, columns),
          9: W.scalar(9, sheet.table == true && rows.count > 1 ? 1 : 0),
        ])
    }
    try writer.update(engine, type: 6267, id: 904546) { _ in
      NativeGrid.axis(columns, at: 1) + NativeGrid.axis(rows.count, at: 4)
    }
    try writer.update("Index/Tables/Tile.iwa", type: 6002, id: 904481) { _ in tile }
    try writer.update("Index/Tables/DataList-904489-2.iwa", type: 6005, id: 904489) { _ in
      W.scalar(1, 1) + W.scalar(2, grid.next) + grid.strings
    }
    for (id, count, size, span) in [
      (904855, rows.count, 26, columns), (904899, columns, 152, rows.count),
    ] {
      try writer.update("Index/Tables/HeaderStorageBucket-\(id)-2.iwa", type: 6006, id: UInt64(id))
      { _ in
        var header = W.scalar(1, 1)
        let width = [UInt8(21)] + NativeGrid.bytes(Float(size).bitPattern)
        for i in 0..<count {
          let item = W.scalar(1, i) + width + W.scalar(3, 0) + W.scalar(4, span)
          header += W.field(2, item)
        }
        return header
      }
    }
    let result = try writer.parts.data()
    let tables = try NumbersCellEditor().tables(in: result)
    guard tables.count == 1, tables[0].rows == rows.count, tables[0].columns == columns,
      tables[0].sheetName == sheet.name
    else { throw W.invalid }
    return result
  }
}

private struct NativeGrid {
  typealias W = NativeWriter
  typealias Failure = Authoring.Failure
  var strings: [UInt8] = []
  var next = 1
  static func bytes<T: FixedWidthInteger>(_ value: T) -> [UInt8] {
    withUnsafeBytes(of: value.littleEndian) { Array($0) }
  }
  // TST.TableRBTree row/column identifier maps. Physical and logical
  // positions coincide in a new unsorted table.
  static func axis(_ count: Int, at base: Int) -> [UInt8] {
    var result: [UInt8] = []
    for _ in 0..<count {
      let id = W.scalar(1, Int.random(in: 1...Int.max)) + W.scalar(2, Int.random(in: 1...Int.max))
      result += W.field(base, id)
    }
    for n in [base + 1, base + 2] {
      for i in 0..<count { result += W.scalar(n, i) }
    }
    return result
  }

  mutating func cell(_ value: Authoring.Cell) throws -> [UInt8] {
    func record(_ kind: UInt8, _ flags: UInt8, _ payload: [UInt8]) -> [UInt8] {
      [5, kind, 0, 0, 0, 0, 0, 0, flags, 0, 0, 0] + payload
    }
    switch value {
    case .empty: return []
    case .text(let text):
      try Authoring.checkText(text, limit: 32768)
      guard strings.count + text.utf8.count <= 4_000_000 else {
        throw Failure.limit("Numbers text exceeds 4 MB")
      }
      let entry = W.scalar(1, next) + W.scalar(2, 1) + W.field(3, Array(text.utf8))
      strings += W.field(3, entry)
      defer { next += 1 }
      return record(3, 8, Self.bytes(UInt32(next)))
    case .boolean(let on): return record(6, 2, Self.bytes((on ? 1.0 : 0.0).bitPattern))
    case .number(let number, let format) where format == nil || format == .general:
      guard number.isFinite,
        let decimal = Decimal(string: String(number), locale: Locale(identifier: "en_US_POSIX")),
        // Verify the stored decimal directly. Converting through NSDecimalNumber.doubleValue
        // can introduce a one-ULP error for everyday prices such as 19.99.
        number == 0 || decimal != 0,
        let bytes = NumbersDecimal128.encode(decimal),
        NumbersDecimal128.value(in: bytes, at: 0) == decimal
      else {
        throw Failure.invalid("Use a finite representable Numbers decimal")
      }
      return record(2, 1, bytes)
    default: throw Failure.unsupported("Use XLSX for formulas and custom cell formats")
    }
  }

  mutating func tile(_ rows: [[Authoring.Cell]]) throws -> [UInt8] {
    var tile = W.scalar(1, 0) + W.scalar(2, 0) + W.scalar(3, 0) + W.scalar(4, rows.count)
    for (i, row) in rows.enumerated() {
      try Task.checkCancellation()
      var old: [UInt8] = []
      var data: [UInt8] = []
      var oldOffsets = [UInt8](repeating: 255, count: 510)
      var offsets = oldOffsets
      var used = 0
      for (column, value) in row.enumerated() {
        let bytes = try cell(value)
        guard !bytes.isEmpty else { continue }
        let range = column * 2..<column * 2 + 2
        oldOffsets.replaceSubrange(range, with: Self.bytes(UInt16(old.count)))
        offsets.replaceSubrange(range, with: Self.bytes(UInt16(data.count)))
        old += [4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        data += bytes
        used += 1
      }
      var info = W.scalar(1, i) + W.scalar(2, used)
      info += W.field(3, old) + W.field(4, oldOffsets)
      info += W.scalar(5, 5) + W.field(6, data) + W.field(7, offsets)
      tile += W.field(5, info)
    }
    return tile + W.scalar(6, 5) + W.scalar(7, 1)
  }
}
