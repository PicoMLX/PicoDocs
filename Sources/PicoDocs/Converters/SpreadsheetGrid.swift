/// Physical worksheet rows and cells, including formatting-only cells.
/// Collections let the converter adapt an existing worksheet without copying it.
struct SheetRow<Cells: Collection> where Cells.Element == SheetCell {
    let index: UInt
    let cells: Cells
}

struct SheetCell {
    let row: UInt
    let column: Int
    let value: SheetValue?
}

enum SheetValue: Equatable {
    case sharedString(Int, fallback: String)
    case inlineString(String)
    case literal(String)
}

/// An A1 address with a one-based row and zero-based column.
struct SpreadsheetCellAddress: Hashable {
    let row: UInt
    let column: Int

    static let maximumRow: UInt = 1_048_576
    static let maximumColumns = 16_384

    init(row: UInt, column: Int) {
        self.row = row
        self.column = column
    }

    init?(reference: String) {
        var row: UInt = 0
        var column = 0
        var hasRow = false
        for byte in reference.utf8 {
            switch byte {
            case 65...90 where !hasRow:
                column = column * 26 + Int(byte - 64)
            case 97...122 where !hasRow:
                column = column * 26 + Int(byte - 96)
            case 48...57 where column > 0:
                hasRow = true
                row = row * 10 + UInt(byte - 48)
            default:
                return nil
            }
            guard row <= Self.maximumRow, column <= Self.maximumColumns else { return nil }
        }
        guard row > 0, column > 0 else { return nil }
        self.row = row
        self.column = column - 1
    }
}
