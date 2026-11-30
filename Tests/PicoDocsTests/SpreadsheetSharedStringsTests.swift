import Foundation
import Testing
import ZIPFoundation
@testable import PicoDocs

struct SpreadsheetSharedStringsTests {
    @Test func combinesRichTextRunsInPOIFixture() throws {
        let strings = try SpreadsheetSharedStrings.read(Self.fixturePart("56511.xlsx"))
        #expect(strings == Array(repeating: "dlgkdflgdfjkl", count: 3))
    }

    @Test func ignoresLegacyPOIItems() throws {
        let strings = try SpreadsheetSharedStrings.read(Self.fixturePart("sample-beta.xlsx"))
        #expect(strings.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func rejectsOversizedItemInPOIFixture() throws {
        let part = try Self.fixturePart("poc-shared-strings.xlsx")
        #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try SpreadsheetSharedStrings.read(part)
        }
    }

    @Test func preservesEscapesInAnExcelSizedString() throws {
        let escaped = String(repeating: "_x0001_", count: 32_767)
        let strings = try SpreadsheetSharedStrings.read(Self.part("<si><t>\(escaped)</t></si>"))
        #expect(strings == [escaped])
    }

    @Test func preservesTextAndEmptyItemsWhileIgnoringNonTextRuns() throws {
        let data = Self.part("""
        <ext:si><t>foreign item</t></ext:si>
        <si>
          <t xml:space="preserve">  A &amp; B </t>
          <r><rPr><t>style metadata</t></rPr><t>α_x0041_</t></r>
          <rPh sb="0" eb="1"><t>phonetic</t></rPh>
          <phoneticPr fontId="0"/>
          <ext:r><t>foreign run</t></ext:r>
          <r><ext:t>foreign text</ext:t><t><![CDATA[ + γ  ]]></t></r>
        </si>
        <si/>
        <si><t>last</t></si>
        """)

        let strings = try SpreadsheetSharedStrings.read(data)
        #expect(strings == ["  A & B α_x0041_ + γ  ", "", "last"])
    }

    @Test func readsPrefixedStrictItems() throws {
        let data = Data("""
        <s:sst xmlns:s="http://purl.oclc.org/ooxml/spreadsheetml/main">
          <s:si><s:r><s:t>first</s:t></s:r><s:r><s:t> second</s:t></s:r></s:si>
        </s:sst>
        """.utf8)

        let strings = try SpreadsheetSharedStrings.read(data)
        #expect(strings == ["first second"])
    }

    @Test func checksActualItemCountAndDecodedUTF8Bytes() throws {
        let data = Self.part("<si><r><t>é</t></r><r><t>猫</t></r></si><si/>")

        let strings = try SpreadsheetSharedStrings.read(data, maximumItems: 2, maximumTextBytes: 5)
        #expect(strings == ["é猫", ""])
        #expect(throws: PicoDocsError.parsingError) {
            _ = try SpreadsheetSharedStrings.read(data, maximumItems: 1, maximumTextBytes: 5)
        }
        #expect(throws: PicoDocsError.parsingError) {
            _ = try SpreadsheetSharedStrings.read(data, maximumItems: 2, maximumTextBytes: 4)
        }
    }

    @Test func rejectsMalformedXMLAndDocumentTypeDeclarations() {
        let malformed = Self.part("<si><t>unclosed</si>")
        var declared = Data("<!DOCTYPE sst>".utf8)
        declared.append(Self.part(""))

        for data in [malformed, declared] {
            #expect(throws: PicoDocsError.fileCorrupted) {
                _ = try SpreadsheetSharedStrings.read(data)
            }
        }
    }

    private static func part(_ children: String) -> Data {
        Data("""
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
             xmlns:ext="urn:extension" count="999" uniqueCount="999">
          \(children)
        </sst>
        """.utf8)
    }

    private static func fixturePart(_ filename: String) throws -> Data {
        let data = try Fixture.corpusData("poi/\(filename)")
        let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
        let part = try ZIPEntryReader.read(archive, path: "xl/sharedStrings.xml", maxBytes: 2 * 1024 * 1024)
        return try #require(part)
    }
}
