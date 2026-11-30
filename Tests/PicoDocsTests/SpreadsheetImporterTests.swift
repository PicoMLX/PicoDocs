import Foundation
import Testing
@testable import PicoDocs

struct SpreadsheetImporterTests {
    @Test(arguments: [
        ("poi/SimpleMacro.xlsm", "Sheet1", 0, 0, "This is a macro workbook"),
        ("poi/CustomXMLMappings.xlsx", "Foglio1", 1, 0, "jerhwkj"),
        ("poi/SimpleStrict.xlsx", "Sheet1", 0, 0, "test"),
        ("poi/SimpleStrict.xlsx", "Sheet Number 2", 0, 0, "This is sheet 2"),
        ("poi/xlsx-jdbc.xlsx", "Sheet_number_1", 0, 0, "Column_1"),
        ("poi/xlsx-jdbc.xlsx", "Sheet_number_1", 1, 1, "foo"),
        ("poi/59746_NoRowNums.xlsx", "Features", 0, 0, "Checked"),
        ("poi/59746_NoRowNums.xlsx", "Features", 1, 1, "[M+Na]+1"),
        ("tika/testEXCEL_signed.xlsx", "Sheet1", 0, 0, "test doc"),
    ])
    func readsWorkbookCells(_ path: String, sheet: String, row: Int, column: Int, value: String) async throws {
        let result = try await Self.convertFixture(path)
        let section = try #require(result.sections.first { $0.sheetName == sheet })
        #expect(section.kind == .sheet)
        let csv = try #require(section.metadata["csv"])
        let rows = CSVConverter.parseCSV(csv)
        try #require(rows.indices.contains(row))
        try #require(rows[row].indices.contains(column))
        #expect(rows[row][column] == value)
    }

    @Test func preservesLegacyBetaWorkbook() async throws {
        let result = try await Self.convertFixture("poi/sample-beta.xlsx")
        #expect(result.sections.map(\.sheetName) == ["Sheet3", "Sheet2", "Sheet1"])
        let sheet = try #require(result.sections.first { $0.sheetName == "Sheet1" })
        let csv = try #require(sheet.metadata["csv"])
        #expect(csv.split(separator: "\n").first == #""0","111""#)
    }

    @Test func importsRelocatedWorkbookWithFilenameHint() async throws {
        let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
        let opc = "http://schemas.openxmlformats.org/package/2006/relationships"
        let spreadsheet = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let files = [
            ("_rels/.rels", """
            <Relationships xmlns="\(opc)">
              <Relationship Id="book" Type="\(office)/officeDocument" Target="office/book.xml"/>
            </Relationships>
            """),
            ("office/book.xml", """
            <workbook xmlns="\(spreadsheet)" xmlns:r="\(office)">
              <sheets><sheet name="Relocated" sheetId="1" r:id="sheet"/></sheets>
            </workbook>
            """),
            ("office/_rels/book.xml.rels", """
            <Relationships xmlns="\(opc)">
              <Relationship Id="sheet" Type="\(office)/worksheet" Target="../data/table.xml"/>
            </Relationships>
            """),
            ("data/table.xml", """
            <worksheet xmlns="\(spreadsheet)">
              <sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>Relocated value</t></is></c></row></sheetData>
            </worksheet>
            """),
        ]
        let data = PagesConverterTests.makeZip(files.map { (name: $0.0, data: Array($0.1.utf8)) })
        let result = try await PicoDocsEngine.convert(data: data, filename: "relocated.xlsx")
        let sheet = try #require(result.sections.first)
        #expect(sheet.sheetName == "Relocated")
        #expect(sheet.metadata["csv"] == #""Relocated value""#)
    }

    @Test func trimsStyleOnlyTerminalRowsWhenPhysicalGridExceedsBudget() async throws {
        let result = try await Self.convertFixture("poi/60384.xlsx")
        let sheet = try #require(result.sections.first)
        #expect(sheet.sheetName == "Tarif")
        let csv = try #require(sheet.metadata["csv"])
        let rows = CSVConverter.parseCSV(csv)
        #expect(rows.count == 9)
        #expect(rows.allSatisfy { $0.count == 3 })
        #expect(rows.first?.first == "Spezifische Parameter")
        #expect(rows.last?.first == "An very very long template text reaching over multiple columns")
    }

    private static func convertFixture(_ path: String) async throws -> ConverterResult {
        let data = try Fixture.corpusData(path)
        return try await PicoDocsEngine.convert(data: data, filename: (path as NSString).lastPathComponent)
    }
}
