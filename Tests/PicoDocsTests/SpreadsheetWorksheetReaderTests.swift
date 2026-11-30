import Foundation
import Testing
import ZIPFoundation
@testable import PicoDocs

struct SpreadsheetWorksheetReaderTests {
    @Test func infersMissingRowAndCellReferencesInPOIFixture() throws {
        let rows = try Self.readFixture("59746_NoRowNums.xlsx", path: "xl/worksheets/sheet.xml")
        #expect(rows.map(\.index) == Array(UInt(1)...71))

        let header = try #require(rows.first)
        #expect(header.cells.map(\.column) == Array(0..<11))
        #expect(header.cells.map(\.value) == [
            "Checked", "Ion", "Charge", "Molecular Weight", "m/z", "RT [min]",
            "FWHM [min]", "# MI", "Area", "Parent Area [%]", "Study File ID",
        ].map { SheetValue.inlineString($0) })

        let second = try #require(rows.dropFirst().first)
        #expect(second.cells.first?.value == .literal("1"))
        #expect(second.cells.dropFirst().first?.value == .inlineString("[M+Na]+1"))
        #expect(second.cells.first(where: { $0.column == 3 })?.value == .literal("644.24222"))
        #expect(second.cells.last?.value == .inlineString("F1"))

        let last = try #require(rows.last)
        #expect(last.cells.map(\.row) == Array(repeating: UInt(71), count: 9))
        #expect(last.cells.first?.value == .inlineString(""))
        #expect(last.cells.last?.value == .literal("0"))
    }

    @Test func readsRichInlineStringInPOIFixture() throws {
        let rows = try Self.readFixture("InlineString.xlsx", path: "xl/worksheets/sheet1.xml")
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.index == 1)
        #expect(row.cells.count == 1)
        let cell = try #require(row.cells.first)
        #expect(cell.row == 1)
        #expect(cell.column == 0)
        #expect(cell.value == .inlineString("😜more text"))
    }

    @Test func readsStrictCoordinatesAndCachedValuesInTheWorksheetNamespace() throws {
        let data = Data("""
        <s:worksheet xmlns:s="http://purl.oclc.org/ooxml/spreadsheetml/main" xmlns:x="urn:extension">
          <s:sheetData>
            <s:row r="3">
              <s:c r="B3" t="inlineStr">
                <s:is>
                  <s:r><s:t xml:space="preserve"> A </s:t></s:r>
                  <s:rPh sb="0" eb="1"><s:t>phonetic</s:t></s:rPh>
                  <s:r><x:t>foreign</x:t><s:t>β_x0041_</s:t></s:r>
                </s:is>
              </s:c>
              <s:c t="s"><s:v>7</s:v></s:c>
              <s:c r="E3" t="n"><s:f>SUM(1,2)</s:f><s:v>3</s:v></s:c>
              <x:c><x:v>foreign</x:v></x:c>
              <s:c t="b"><s:v>1</s:v></s:c>
              <s:c t="e"><s:v>#DIV/0!</s:v></s:c>
              <s:c t="d"><s:v>2026-11-29T00:00:00Z</s:v></s:c>
              <s:c t="str"><s:v><![CDATA[value < two]]></s:v></s:c>
              <s:c s="1"/>
            </s:row>
            <s:row>
              <s:c><s:v>42</s:v></s:c>
              <s:c><s:f>1 + 1</s:f></s:c>
            </s:row>
          </s:sheetData>
        </s:worksheet>
        """.utf8)
        let rows = try SpreadsheetWorksheetReader.read(data, hasSharedStrings: true)

        #expect(rows.map(\.index) == [3, 4])
        let first = try #require(rows.first)
        #expect(first.cells.map(\.column) == [1, 2, 4, 5, 6, 7, 8, 9])
        #expect(first.cells.map(\.value) == [
            .inlineString(" A β_x0041_"), .sharedString(7, fallback: "7"), .literal("3"),
            .literal("1"), .literal("#DIV/0!"), .literal("2026-11-29T00:00:00Z"),
            .literal("value < two"), nil,
        ])
        let second = try #require(rows.dropFirst().first)
        #expect(second.cells.map(\.row) == [4, 4])
        #expect(second.cells.map(\.column) == [0, 1])
        #expect(second.cells.map(\.value) == [.literal("42"), nil])
    }

    @Test(arguments: [
        #"<row r="0"/>"#,
        #"<row r="1048577"/>"#,
        #"<row r="1048576"/><row/>"#,
        #"<row r="2"><c r="A3"/></row>"#,
        #"<row r="2"/><row r="2"/>"#,
        #"<row><c/><c r="A1"/></row>"#,
        #"<row><c r="XFE1"/></row>"#,
        #"<row><c r="XFD1"/><c/></row>"#,
    ])
    func rejectsInvalidAndDuplicateCoordinates(_ rows: String) {
        #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try SpreadsheetWorksheetReader.read(Self.worksheet(rows))
        }
    }

    @Test func acceptsLastExcelCell() throws {
        let rows = try SpreadsheetWorksheetReader.read(Self.worksheet(#"<row r="1048576"><c r="XFD1048576"/></row>"#))
        let cell = try #require(rows.first?.cells.first)
        #expect(cell.row == 1_048_576)
        #expect(cell.column == 16_383)
        #expect(cell.value == nil)
    }

    @Test func rejectsAnInertDocumentTypeDeclaration() {
        var data = Data("<!DOCTYPE worksheet>".utf8)
        data.append(Self.worksheet(""))
        #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try SpreadsheetWorksheetReader.read(data)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func streamsFortyThousandRows() throws {
        let rowCount = 40_000
        let row = "<row><c><v>1</v></c><c><v>2</v></c><c><v>3</v></c><c><v>4</v></c></row>"
        let data = Self.worksheet(String(repeating: row, count: rowCount))
        let clock = ContinuousClock()
        let start = clock.now
        let rows = try SpreadsheetWorksheetReader.read(data)
        print("40,000 × 4 worksheet parse took \(clock.now - start)")

        #expect(rows.count == rowCount)
        let first = try #require(rows.first)
        #expect(first.index == 1)
        #expect(first.cells.map(\.column) == [0, 1, 2, 3])
        let last = try #require(rows.last)
        #expect(last.index == UInt(rowCount))
        #expect(last.cells.map(\.row) == Array(repeating: UInt(rowCount), count: 4))
        #expect(last.cells.map(\.value) == [.literal("1"), .literal("2"), .literal("3"), .literal("4")])
    }

    private static func worksheet(_ rows: String) -> Data {
        Data("""
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData>\(rows)</sheetData>
        </worksheet>
        """.utf8)
    }

    private static func readFixture(_ name: String, path: String) throws -> [SheetRow<[SheetCell]>] {
        let data = try Fixture.corpusData("poi/\(name)")
        let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
        let sheet = try ZIPEntryReader.read(archive, path: path, maxBytes: 1024 * 1024)
        return try SpreadsheetWorksheetReader.read(#require(sheet))
    }
}
