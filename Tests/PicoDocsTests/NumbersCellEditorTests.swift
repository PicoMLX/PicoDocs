import Foundation
import Testing
import ZIPFoundation
@testable import PicoDocs

@Suite("Native Numbers cell editing")
struct NumbersCellEditorTests {
    private static let forecastTile = "Index/Tables/Tile.iwa"
    private static let forecastStrings = "Index/Tables/DataList-904549.iwa"

    @Test func appAuthoredEditsPreserveFormattingAndTheOtherTable() throws {
        let source = try Self.fixture()
        let editor = NumbersCellEditor()
        let tables = try editor.tables(in: source)
        let forecast = try #require(tables.first { $0.name == "Forecast" })
        let reserve = try #require(tables.first { $0.name == "Reserve" })
        #expect(tables.count == 2)
        #expect(forecast.sheetName == "Stations")
        #expect(reserve.sheetID == forecast.sheetID)
        let station = Self.address(forecast, column: 1)
        let budget = Self.address(forecast, column: 2)
        let reserveStation = Self.address(reserve, column: 1)
        let reserveBudget = Self.address(reserve, column: 2)
        #expect(try editor.value(at: station, in: source) == .text("North"))
        #expect(try editor.value(at: budget, in: source) == .number(12.25))
        #expect(try editor.value(at: Self.address(forecast, column: 4), in: source) == nil)

        let edited = try editor.applyEdits([
            .init(address: station, expected: .text("North"), replacement: .text("South")),
            .init(address: budget, expected: .number(12.25), replacement: .number(18.75)),
        ], to: source)

        #expect(try editor.tables(in: edited) == tables)
        #expect(try editor.value(at: station, in: edited) == .text("South"))
        #expect(try editor.value(at: budget, in: edited) == .number(18.75))
        #expect(try editor.value(at: reserveStation, in: edited) == .text("North"))
        #expect(try editor.value(at: reserveBudget, in: edited) == .number(100.75))
        #expect(try Self.changedMembers(source, edited) == [Self.forecastTile, Self.forecastStrings])

        let originalTile = try IWAEditingPackage(source).stream(at: Self.forecastTile)
        let editedTile = try IWAEditingPackage(edited).stream(at: Self.forecastTile)
        let numericPayload = try Self.forecastNumericPayload(in: originalTile)
        try #require(originalTile.count == editedTile.count)
        #expect(editedTile[numericPayload] != originalTile[numericPayload])
        // Every byte outside B2's decimal payload, including B2's style and
        // format keys, the row offsets, and C2's cached formula, stays intact.
        #expect(editedTile[..<numericPayload.lowerBound] == originalTile[..<numericPayload.lowerBound])
        #expect(editedTile[numericPayload.upperBound...] == originalTile[numericPayload.upperBound...])
    }

    @Test func replaysDuplicateTargetsAndUnsupportedEditsAreRejected() throws {
        let source = try Self.fixture()
        let editor = NumbersCellEditor()
        let tables = try editor.tables(in: source)
        let forecast = try #require(tables.first { $0.name == "Forecast" })
        let station = Self.address(forecast, column: 1)
        let budget = Self.address(forecast, column: 2)
        let projection = Self.address(forecast, column: 3)
        let textEdit = NumbersCellEditor.Edit(address: station, expected: .text("North"), replacement: .text("South"))
        let edited = try editor.applyEdits([textEdit], to: source)
        #expect(try Self.changedMembers(source, edited) == [Self.forecastStrings])

        #expect(throws: NumbersCellEditor.EditError.staleValue) {
            _ = try editor.applyEdits([textEdit], to: edited)
        }
        #expect(throws: NumbersCellEditor.EditError.unsupportedCell) {
            _ = try editor.value(at: projection, in: source)
        }
        let rejected: [(NumbersCellEditor.Edit, NumbersCellEditor.EditError)] = [
            (textEdit, .duplicateTarget),
            (.init(address: budget, expected: .number(99), replacement: .number(18.75)), .staleValue),
            (.init(address: projection, expected: .number(36.75), replacement: .number(0)), .unsupportedCell),
            (.init(address: budget, expected: .number(12.25), replacement: .text(" twelve ")), .invalidReplacement),
        ]
        for (edit, error) in rejected {
            #expect(throws: error) { _ = try editor.applyEdits([textEdit, edit], to: source) }
        }
        #expect(try editor.value(at: station, in: source) == .text("North"))
        #expect(try editor.value(at: budget, in: source) == .number(12.25))
    }

    private static func fixture() throws -> Data {
        // Synthetic workbook authored and saved in Apple Numbers, with two
        // tables, independently stored station labels, and currency formulas.
        try Fixture.data("numbers-editor-formatted-stations", "numbers")
    }

    private static func address(_ table: NumbersCellReader.Table, column: Int) -> NumbersCellEditor.Address {
        .init(sheetID: table.sheetID, modelID: table.modelID, row: 2, column: column)
    }

    private static func changedMembers(_ source: Data, _ edited: Data) throws -> Set<String> {
        let before = try Archive(data: source, accessMode: .read, pathEncoding: nil)
        let after = try Archive(data: edited, accessMode: .read, pathEncoding: nil)
        #expect(Set(before.map(\.path)) == Set(after.map(\.path)))
        var changed = Set<String>()
        for entry in before where entry.type == .file {
            let old = try ZIPEntryReader.read(before, entry: entry, maxBytes: 1 << 20)
            let new = try ZIPEntryReader.read(after, path: entry.path, maxBytes: 1 << 20)
            let oldBytes = try #require(old)
            let newBytes = try #require(new)
            if oldBytes != newBytes { changed.insert(entry.path) }
        }
        return changed
    }

    private static func forecastNumericPayload(in stream: [UInt8]) throws -> Range<Int> {
        let records = try IWAEditWire.objects(in: stream)
        let tile = try #require(records.first { $0.type == 6002 })
        let fields = try IWAEditWire.fields(in: stream, range: tile.payload)
        let rows = try fields.filter { $0.number == 5 }.map { try IWAEditWire.fields(in: stream, range: $0.value) }
        let row = try #require(rows.first { $0.contains { $0.number == 1 && $0.scalar == 1 } })
        let buffer = try #require(row.first { $0.number == 6 })
        let offsets = try #require(row.first { $0.number == 7 })
        try #require(offsets.value.count >= 4)
        let offset = offsets.value.lowerBound + 2 // B2's little-endian tile offset
        let cell = buffer.value.lowerBound + Int(stream[offset]) + (Int(stream[offset + 1]) << 8)
        let decimal = (cell + 12)..<(cell + 28)
        try #require(decimal.upperBound <= buffer.value.upperBound)
        return decimal
    }
}
