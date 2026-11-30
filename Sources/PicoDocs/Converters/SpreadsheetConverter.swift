//
//  SpreadsheetConverter.swift
//  PicoDocs
//
//  Converts XLSX workbook parts into one Markdown and CSV section per worksheet.
//

import Foundation
import ZIPFoundation

public struct SpreadsheetConverter: DocumentConverter {

    public init() {}

    public func accepts(_ info: StreamInfo) -> Bool {
        info.detectedFormat == .xlsx
    }

    public func convert(_ data: Data, info: StreamInfo) async throws -> ConverterResult {
        try Task.checkCancellation()
        guard let archive = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else {
            throw PicoDocsError.fileCorrupted
        }
        let package = try SpreadsheetPackage(archive: archive)
        let properties = try WordConverter.coreProperties(archive)
        let sharedStrings = try package.sharedStringsPath.map { path in
            try SpreadsheetSharedStrings.read(package.readPart(path, maximumBytes: SpreadsheetSharedStrings.maximumPartBytes))
        }

        var sections: [DocumentSection] = []
        var projectionBudget = SpreadsheetProjectionBudget()

        for sheet in package.sheets {
            let part = try package.readPart(sheet.partPath, maximumBytes: SpreadsheetWorksheetReader.maximumPartBytes)
            let rows = try SpreadsheetWorksheetReader.read(part, hasSharedStrings: sharedStrings != nil)
            let table = try Self.markdownTable(
                rows: rows,
                sharedString: { index in
                    guard let sharedStrings, sharedStrings.indices.contains(index) else { return nil }
                    return sharedStrings[index]
                },
                sheetName: sheet.name,
                projectionBudget: &projectionBudget
            )
            sections.append(DocumentSection(
                title: sheet.name,
                kind: .sheet,
                markdown: table.markdown,
                sheetName: sheet.name,
                metadata: ["csv": table.csv]
            ))
        }

        guard !sections.isEmpty else { throw PicoDocsError.emptyDocument }
        let title = properties.title ?? package.sheets.map(\.name).joined(separator: ", ")
        return ConverterResult(title: title, author: properties.author, sections: sections)
    }

    // MARK: - Markdown table

    static func markdownTable<Rows: Collection, Cells: Collection>(
        rows: Rows,
        sharedString: (Int) -> String?,
        sheetName: String?,
        projectionBudget: inout SpreadsheetProjectionBudget,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) throws -> (markdown: String, csv: String) where Rows.Element == SheetRow<Cells> {
        var columnCount = 0, rowCount = 0
        var valueColumnCount = 0, valueRowCount = 0
        try projectionBudget.reservePhysicalRows(rows.count)
        // Both passes below visit every admitted row and cell (up to a million)
        // before `materializeGrid` checks cancellation, so poll as they go.
        var visits = 0
        var seenRows: Set<UInt> = []
        for row in rows {
            try checkpoint(&visits, isCancelled)
            guard row.index > 0, row.index <= 1_048_576, seenRows.insert(row.index).inserted else { throw PicoDocsError.fileCorrupted }
            rowCount = max(rowCount, Int(clamping: row.index))
            var seenColumns: Set<Int> = []
            for cell in row.cells {
                try checkpoint(&visits, isCancelled)
                guard cell.row == row.index else { throw PicoDocsError.fileCorrupted }
                let column = cell.column
                // Bound the set before insertion and reject physical duplicates,
                // including empty cells that consume no decoded-value budget.
                guard column >= 0, column < 16_384 else { throw PicoDocsError.parsingError }
                guard seenColumns.insert(column).inserted else { throw PicoDocsError.fileCorrupted }
                columnCount = max(columnCount, column + 1)
                if cell.value != nil {
                    valueRowCount = max(valueRowCount, Int(clamping: row.index))
                    valueColumnCount = max(valueColumnCount, column + 1)
                }
            }
        }
        // Preserve formatting-only positions when the dense grid fits.
        // Some workbooks apply styles through the last Excel row or column.
        if columnCount > 0, rowCount > 1_000_000 / columnCount {
            rowCount = valueRowCount
            columnCount = valueColumnCount
        }
        guard columnCount > 0 else {
            try projectionBudget.reserveGrid(rows: 0, columns: 0, name: sheetName)
            return ("", "")
        }
        // Bound dense materialization: sparse files can point at the final Excel
        // coordinate with only a few bytes of XML.
        guard columnCount <= 16_384, rowCount > 0, rowCount <= 1_048_576,
              rowCount <= 1_000_000 / columnCount else { throw PicoDocsError.parsingError }
        // Reserve both serialized projections plus the decoded cell storage before
        // expanding repeated shared strings. The budget is shared by all sheets.
        try projectionBudget.reserveGrid(rows: rowCount, columns: columnCount, name: sheetName)
        // Imported grids must fit the same retained storage used when re-exported.
        try projectionBudget.reserveWriterStorage(rows: rowCount, columns: columnCount)
        var grid: [Int: [String]] = [:]
        for row in rows {
            try checkpoint(&visits, isCancelled)
            let rowIndex = Int(clamping: row.index)
            guard rowIndex > 0 else { throw PicoDocsError.fileCorrupted }
            let insideGrid = rowIndex <= rowCount
            var values = insideGrid ? Array(repeating: "", count: columnCount) : []
            for cell in row.cells {
                try checkpoint(&visits, isCancelled)
                guard let cellValue = cell.value else { continue }
                let column = cell.column
                guard insideGrid, column >= 0, column < columnCount else { throw PicoDocsError.fileCorrupted }
                let value = cellText(cellValue, sharedString: sharedString)
                try projectionBudget.reserveValue(value)
                values[column] = value
            }
            if insideGrid { grid[rowIndex] = values }
        }
        return try materializeGrid(grid, rows: rowCount, columns: columnCount, sheetName: sheetName)
    }

    /// Counts one row or cell visit and polls `isCancelled` every 64 visits.
    private static func checkpoint(_ visits: inout Int, _ isCancelled: () -> Bool) throws {
        visits += 1
        if visits % 64 == 0, isCancelled() { throw CancellationError() }
    }

    static func materializeGrid(_ grid: [Int: [String]], rows rowCount: Int, columns columnCount: Int, sheetName: String?) throws -> (markdown: String, csv: String) {
        try Task.checkCancellation()
        guard rowCount > 0 else { return ("", "") }
        var out = "", csvRows: [String] = []
        if let sheetName, !sheetName.isEmpty { out += "## \(sheetName)\n\n" }
        for index in 1...rowCount {
            if index % 64 == 0 { try Task.checkCancellation() }
            let values = grid[index] ?? Array(repeating: "", count: columnCount)
            csvRows.append(values.map { "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }.joined(separator: ","))
            out += "| " + values.map(markdownCell).joined(separator: " | ") + " |\n"
            if index == 1 { out += "| " + Array(repeating: "---", count: columnCount).joined(separator: " | ") + " |\n" }
        }
        return (out, csvRows.joined(separator: "\n"))
    }

    private static func cellText(_ value: SheetValue, sharedString: (Int) -> String?) -> String {
        let raw: String
        switch value {
        case let .sharedString(index, fallback):
            raw = sharedString(index) ?? fallback
        case let .inlineString(text), let .literal(text):
            raw = text
        }
        return SpreadsheetMLText.decode(raw)
    }

    private static func markdownCell(_ raw: String) -> String {
        // Markdown table cells are single-line; escape pipes and flatten newlines
        // (including Windows CRLF and bare CR, common in Excel-on-Windows files).
        let canonical = MarkdownLiteral.escapePunctuation(raw, characters: #"\`*_{}[]<>|$"#)
        return canonical
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}
