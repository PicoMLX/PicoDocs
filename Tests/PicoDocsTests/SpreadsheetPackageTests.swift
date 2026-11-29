import Foundation
import Testing
import ZIPFoundation
@testable import PicoDocs

struct SpreadsheetPackageTests {
    private static let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let workbook = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

    @Test func minimalWorkbook() throws {
        let package = try Self.open(ConverterTests.xlsx(sheetXML: "<worksheet/>"))
        #expect(package.sheets == [.init(name: "Sheet1", partPath: "xl/worksheets/sheet1.xml")])
        #expect(package.sharedStringsPath == nil)
    }

    @Test(arguments: [
        ("xlsx-jdbc.xlsx", ["Sheet_number_1"]),
        ("SimpleStrict.xlsx", ["Sheet1", "Sheet Number 2"]),
        ("SimpleMacro.xlsm", ["Sheet1", "Sheet2", "Sheet3"]),
        ("CustomXMLMappings.xlsx", ["Foglio1", "Foglio2", "Foglio3"]),
    ])
    func publicFixtures(_ filename: String, sheetNames: [String]) throws {
        let package = try Self.open(Fixture.corpusData("poi/\(filename)"))
        #expect(package.sheets.map(\.name) == sheetNames)
        #expect(package.sheets.map(\.partPath) == sheetNames.indices.map { "xl/worksheets/sheet\($0 + 1).xml" })
        #expect(package.sharedStringsPath == "xl/sharedStrings.xml")
    }

    @Test func followsWorkbookOrderAndSkipsSheetsWithoutCells() throws {
        let workbook = """
        <s:workbook xmlns:s="\(Self.workbook)" xmlns:ref="\(Self.office)">
          <s:sheets>
            <s:sheet name="Second part" ref:id="r2"/>
            <s:sheet name="Chart" ref:id="chart"/>
            <s:sheet name="First part" alternate:id="r1" xmlns:alternate="\(Self.office)"/>
            <s:sheet name="Dialog" ref:id="dialog"/>
          </s:sheets>
        </s:workbook>
        """
        let links = Self.relationships("""
        <Relationship Id="r1" Type="\(Self.office)/worksheet" Target="../cells/one.xml"/>
        <Relationship Id="chart" Type="\(Self.office)/chartsheet" Target="chart.xml"/>
        <Relationship Id="r2" Type="\(Self.office)/worksheet" Target="/cells/two%C3%A9.xml"/>
        <Relationship Id="dialog" Type="\(Self.office)/dialogsheet" Target="dialog.xml"/>
        <Relationship Id="strings" Type="\(Self.office)/sharedStrings" Target="/strings.xml"/>
        """)
        let package = try Self.open(Self.zip([
            ("_rels/.rels", Self.relationships("<Relationship Id=\"w\" Type=\"\(Self.office)/officeDocument\" Target=\"desk/book.xml\"/>")),
            ("desk/book.xml", workbook),
            ("desk/_rels/book.xml.rels", links),
            ("cells/one.xml", "<worksheet/>"),
            ("cells/two%c3%a9.xml", "<worksheet/>"),
            ("strings.xml", "<sst/>"),
        ]))
        #expect(package.sheets == [
            .init(name: "Second part", partPath: "cells/two%c3%a9.xml"),
            .init(name: "First part", partPath: "cells/one.xml"),
        ])
        #expect(package.sharedStringsPath == "strings.xml")
    }

    @Test(arguments: ["officeDocument", "worksheet", "sharedStrings"])
    func ignoresForeignRelationshipTypes(_ localName: String) throws {
        let foreign = """
        <Relationship Id="extension" Type="https://example.test/relationships/\(localName)" Target="extension.xml"/>
        """
        let workbook = """
        <workbook xmlns="\(Self.workbook)" xmlns:r="\(Self.office)">
          <sheets>
            <sheet name="Sheet1" r:id="sheet"/>
            \(localName == "worksheet" ? #"<sheet name="Extension" r:id="extension"/>"# : "")
          </sheets>
        </workbook>
        """
        let root = Self.relationships("""
        <Relationship Id="book" Type="\(Self.office)/officeDocument" Target="book.xml"/>
        \(localName == "officeDocument" ? foreign : "")
        """)
        let links = Self.relationships("""
        <Relationship Id="sheet" Type="\(Self.office)/worksheet" Target="sheet.xml"/>
        <Relationship Id="strings" Type="\(Self.office)/sharedStrings" Target="strings.xml"/>
        \(localName == "officeDocument" ? "" : foreign)
        """)
        let package = try Self.open(Self.zip([
            ("_rels/.rels", root),
            ("book.xml", workbook),
            ("_rels/book.xml.rels", links),
            ("sheet.xml", "<worksheet/>"),
            ("strings.xml", "<sst/>"),
            ("extension.xml", "<extension/>"),
        ]))
        #expect(package.sheets == [.init(name: "Sheet1", partPath: "sheet.xml")])
        #expect(package.sharedStringsPath == "strings.xml")
    }

    @Test func rejectsDocumentTypeDeclarations() throws {
        let relationships = Self.relationships("<Relationship Id=\"w\" Type=\"\(Self.office)/officeDocument\" Target=\"book.xml\"/>")
        let workbook = "<workbook xmlns=\"\(Self.workbook)\"><sheets/></workbook>"
        let files = [
            ("_rels/.rels", relationships),
            ("_rels/book.xml.rels", Self.relationships("")),
            ("book.xml", "<!DOCTYPE workbook>" + workbook),
        ]
        #expect(throws: PicoDocsError.fileCorrupted) { try Self.open(Self.zip(files)) }
    }

    private static func open(_ data: Data) throws -> SpreadsheetPackage {
        try SpreadsheetPackage(archive: Archive(data: data, accessMode: .read))
    }

    private static func relationships(_ children: String) -> String {
        """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \(children)
        </Relationships>
        """
    }

    private static func zip(_ files: [(String, String)]) -> Data {
        PagesConverterTests.makeZip(files.map { (name: $0.0, data: Array($0.1.utf8)) })
    }
}
