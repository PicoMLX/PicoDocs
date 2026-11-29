import Testing
@testable import PicoDocs

@Suite("Native Numbers cell lookup")
struct NumbersCellReaderTests {
    @Test func rejectsMalformedTileEnvelopeTail() throws {
        let source = try IWAEditingPackage(Fixture.data("sample", "numbers"))
        let path = try #require(source.paths.first { $0.hasPrefix("Index/Tables/Tile-") })
        var stream = try source.stream(at: path)
        stream.append(0x80) // A truncated ArchiveInfo length after a complete tile.
        let damaged = try source.replacingStreams([path: stream])
        #expect(throws: PicoDocsError.fileCorrupted) {
            try NumbersCellReader(data: damaged)
        }
    }

    @Test func realWorkbookAddressesAndValues() throws {
        let reader = try NumbersCellReader(data: Fixture.data("sample", "numbers"))
        #expect(reader.tables.count == 10)
        let data = try #require(reader.tables.first { $0.sheetName == "Data_Rows" })
        let sources = try #require(reader.tables.first { $0.sheetName == "Sources" })
        #expect(try reader.text(sheetID: data.sheetID, modelID: data.modelID, row: 2, column: 1) == "T-0001")
        #expect(try reader.text(sheetID: data.sheetID, modelID: data.modelID, row: 2, column: 5) == "Critical")
        #expect(try reader.text(sheetID: sources.sheetID, modelID: sources.modelID, row: 2, column: 1) == "SRC-001")
        #expect(try reader.text(sheetID: sources.sheetID, modelID: sources.modelID, row: 2, column: 5) == nil)
        #expect(throws: NumbersCellReader.LookupError.unknownTable) {
            try reader.text(sheetID: sources.sheetID, modelID: data.modelID, row: 2, column: 1)
        }
        #expect(throws: NumbersCellReader.LookupError.coordinateOutOfBounds) {
            try reader.text(sheetID: data.sheetID, modelID: data.modelID, row: 0, column: 1)
        }
        #expect(throws: NumbersCellReader.LookupError.unsupportedStorage) {
            try reader.text(sheetID: data.sheetID, modelID: data.modelID, row: 2, column: 6)
        }
    }
}
