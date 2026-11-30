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
