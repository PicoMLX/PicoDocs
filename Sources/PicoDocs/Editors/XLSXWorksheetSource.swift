import Foundation

/// Source ranges for just the requested cells in a worksheet.
struct XLSXWorksheetSource {
    typealias Address = SpreadsheetCellAddress
    typealias Element = OOXMLSourceXML.Element
    typealias EditError = XLSXCellEditor.EditError

    struct Cell {
        let element: Element
        var value: Element?
        var inlineText: Element?
        var unsupported = false
    }

    let bytes: [UInt8]
    let cells: [Address: Cell]
    let blocked: Set<Address>

    init(_ data: Data, targets: Set<Address>) throws {
        bytes = Array(data)
        var namespace: String?
        var row: UInt = 0
        var column = -1
        var rows = Set<UInt>()
        var columns = Set<Int>()
        var sheetDataSeen = false
        var selected: Cell?
        var matches: [Address: Cell] = [:]
        var blocked = Set<Address>()

        try OOXMLSourceXML.scan(data, unsupported: EditError.unsupportedWorkbook) { element, ancestors, closing in
            let depth = ancestors.count
            let parent = ancestors.last?.name
            if depth == 0, !closing {
                guard element.name == "worksheet", Self.namespaces.contains(element.namespace) else {
                    throw EditError.unsupportedWorkbook
                }
                namespace = element.namespace
            }
            if element.namespace == namespace, !closing {
                switch (depth, parent, element.name) {
                case (1, "worksheet", "sheetData"):
                    guard !sheetDataSeen else { throw PicoDocsError.fileCorrupted }
                    sheetDataSeen = true
                case (1, "worksheet", "sheetProtection"):
                    blocked.formUnion(targets)
                case (2, "sheetData", "row") where ancestors[1].namespace == namespace:
                    let reference = element.attributes["r"]
                    let parsed = reference.flatMap(UInt.init)
                    let next = parsed ?? (row + 1)
                    guard reference == nil || parsed != nil,
                          next > 0, next <= Address.maximumRow, rows.insert(next).inserted else {
                        throw PicoDocsError.fileCorrupted
                    }
                    row = next
                    column = -1
                    columns.removeAll(keepingCapacity: true)
                case (3, "row", "c") where ancestors[1].name == "sheetData"
                    && ancestors[1].namespace == namespace && ancestors[2].namespace == namespace:
                    let address: Address
                    if let reference = element.attributes["r"] {
                        guard let parsed = Address(reference: reference), parsed.row == row else {
                            throw PicoDocsError.fileCorrupted
                        }
                        address = parsed
                    } else {
                        address = Address(row: row, column: column + 1)
                    }
                    guard address.column < Address.maximumColumns, columns.insert(address.column).inserted else {
                        throw PicoDocsError.fileCorrupted
                    }
                    column = address.column
                    if targets.contains(address) {
                        selected = Cell(element: element, unsupported: element.attributes["cm"] != nil || element.attributes["vm"] != nil)
                    }
                case (2, "mergeCells", "mergeCell") where ancestors[1].namespace == namespace,
                    (4, "c", "f") where ancestors[1].name == "sheetData" && ancestors[2].name == "row"
                        && ancestors[1...3].allSatisfy({ $0.namespace == namespace }):
                    if let reference = element.attributes["ref"] {
                        try Self.blockRange(reference, targets: targets, blocked: &blocked)
                    }
                default:
                    break
                }
            }

            guard closing, selected != nil else { return }
            if depth == 3, element.opening == selected?.element.opening {
                matches[Address(row: row, column: column)] = selected
                selected = nil
            } else if depth == 4, parent == "c" {
                guard element.namespace == namespace else { selected?.unsupported = true; return }
                switch element.name {
                case "v":
                    if selected?.value != nil { selected?.unsupported = true }
                    selected?.value = element
                case "is":
                    if selected?.inlineText == nil || !element.attributes.isEmpty { selected?.unsupported = true }
                default:
                    // Formula cells and cell-local extension data aren't editable.
                    selected?.unsupported = true
                }
            } else if depth == 5, parent == "is" {
                guard element.namespace == namespace, element.name == "t", selected?.inlineText == nil,
                      element.attributes.keys.allSatisfy({ $0 == "xml:space" }) else {
                    selected?.unsupported = true
                    return
                }
                selected?.inlineText = element
            }
        }
        guard namespace != nil else { throw EditError.unsupportedWorkbook }
        cells = matches
        self.blocked = blocked
    }

    static let namespaces: Set<String> = [
        "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
        "http://purl.oclc.org/ooxml/spreadsheetml/main",
    ]

    private static func blockRange(_ reference: String, targets: Set<Address>, blocked: inout Set<Address>) throws {
        let ends = reference.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = ends.first, let last = ends.last,
              let lower = Address(reference: String(first)), let upper = Address(reference: String(last)),
              lower.row <= upper.row, lower.column <= upper.column else { throw EditError.unsupportedWorkbook }
        for target in targets where (lower.row...upper.row).contains(target.row)
            && (lower.column...upper.column).contains(target.column) {
            blocked.insert(target)
        }
    }
}
