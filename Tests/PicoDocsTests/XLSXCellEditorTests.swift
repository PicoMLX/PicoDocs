import Foundation
import SwiftSoup
import Testing
import ZIPFoundation
@testable import PicoDocs

struct XLSXCellEditorTests {
    private static let sharedCell = XLSXCellEditor.Address(sheetName: "FinanceLibTests", cell: "p1")
    private static let sharedPeer = XLSXCellEditor.Address(sheetName: "FinanceLibTests", cell: "B2")
    private static let styledNumber = XLSXCellEditor.Address(sheetName: "StatsLibTests", cell: "B1")
    private static let dependentFormula = XLSXCellEditor.Address(sheetName: "StatsLibTests", cell: "G1")
    private static let unchangedCell = XLSXCellEditor.Address(sheetName: "misc", cell: "C1")
    private static let financePart = "xl/worksheets/sheet2.xml"
    private static let statisticsPart = "xl/worksheets/sheet3.xml"

    @Test func editsAnExternallyAuthoredWorkbookAndPreservesUnrelatedParts() throws {
        let original = try Self.fixture()
        let editor = XLSXCellEditor()
        let replacement = " rate & <margin> _x0041_ "
        #expect(try editor.value(at: Self.sharedCell, in: original) == .text("r"))
        #expect(try editor.value(at: Self.sharedPeer, in: original) == .text("r"))
        #expect(try editor.value(at: Self.styledNumber, in: original) == .number(1))

        let edited = try editor.applyEdits([
            .init(address: Self.sharedCell, expected: .text("r"), replacement: .text(replacement)),
            .init(address: Self.styledNumber, expected: .number(1), replacement: .number(2)),
        ], to: original)

        #expect(try editor.value(at: Self.sharedCell, in: edited) == .text(replacement))
        #expect(try editor.value(at: Self.sharedPeer, in: edited) == .text("r"))
        #expect(try editor.value(at: Self.styledNumber, in: edited) == .number(2))
        #expect(try editor.value(at: Self.unchangedCell, in: edited) == .number(1))

        let originalParts = try Self.parts(of: original)
        let editedParts = try Self.parts(of: edited)
        #expect(Set(originalParts.keys) == Set(editedParts.keys))
        let changed = Set(originalParts.keys.filter { originalParts[$0] != editedParts[$0] })
        #expect(changed.subtracting(["xl/workbook.xml"]) == [Self.financePart, Self.statisticsPart])
        #expect(editedParts["xl/worksheets/sheet4.xml"] == originalParts["xl/worksheets/sheet4.xml"])
        #expect(editedParts["xl/sharedStrings.xml"] == originalParts["xl/sharedStrings.xml"])

        let finance = try Self.xmlPart(Self.financePart, in: editedParts)
        let editedText = try #require(finance.select("c[r=P1]").first())
        let peer = try #require(finance.select("c[r=B2]").first())
        #expect(try editedText.attr("s") == "16")
        #expect(try peer.attr("t") == "s")
        #expect(try peer.getElementsByTag("v").first()?.text() == "70")

        let statistics = try Self.xmlPart(Self.statisticsPart, in: editedParts)
        let numeric = try #require(statistics.select("c[r=B1]").first())
        let formula = try #require(statistics.select("c[r=G1]").first())
        #expect(try numeric.attr("s") == "15")
        #expect(try formula.getElementsByTag("f").first()?.text() == "-1*B1")
        #expect(try formula.getElementsByTag("v").first()?.text() == "-1")
    }

    @Test func rejectsStaleAndUnsupportedBatches() throws {
        let original = try Self.fixture()
        let originalParts = try Self.parts(of: original)
        let editor = XLSXCellEditor()
        let firstEdit = XLSXCellEditor.Edit(address: Self.sharedCell, expected: .text("r"), replacement: .text("rate"))
        let rejectedEdits: [(XLSXCellEditor.Edit, XLSXCellEditor.EditError)] = [
            (.init(address: Self.styledNumber, expected: .number(9), replacement: .number(2)), .staleValue),
            (.init(address: Self.dependentFormula, expected: .number(-1), replacement: .number(-2)), .unsupportedCell),
            (.init(address: Self.styledNumber, expected: .number(1), replacement: .text("1")), .invalidReplacement),
            (.init(address: Self.styledNumber, expected: .number(1), replacement: .number(.infinity)), .invalidReplacement),
            (.init(address: .init(sheetName: "FinanceLibTests", cell: "P1"),
                   expected: .text("r"), replacement: .text("duplicate")), .duplicateTarget),
        ]
        for (rejected, error) in rejectedEdits {
            #expect(throws: error) {
                _ = try editor.applyEdits([firstEdit, rejected], to: original)
            }
            #expect(try editor.value(at: Self.sharedCell, in: original) == .text("r"))
            #expect(try editor.value(at: Self.styledNumber, in: original) == .number(1))
        }
        #expect(try Self.parts(of: original) == originalParts)
    }

    @Test func reportsMissingCellsAndRejectsFormulaLookups() throws {
        let original = try Self.fixture()
        let editor = XLSXCellEditor()
        let missing = XLSXCellEditor.Address(sheetName: "StatsLibTests", cell: "Z100")
        #expect(try editor.value(at: missing, in: original) == nil)
        #expect(throws: XLSXCellEditor.EditError.unsupportedCell) {
            _ = try editor.value(at: Self.dependentFormula, in: original)
        }
        #expect(throws: XLSXCellEditor.EditError.invalidAddress) {
            _ = try editor.value(at: .init(sheetName: "StatsLibTests", cell: "XFE1"), in: original)
        }
        #expect(try editor.applyEdits([], to: original) == original)
        #expect(try editor.applyEdits([
            .init(address: Self.styledNumber, expected: .number(1), replacement: .number(1)),
        ], to: original) == original)
    }

    private static func fixture() throws -> Data {
        try Fixture.corpusData("poi/FormulaEvalTestData_Copy.xlsx")
    }

    private static func parts(of workbook: Data) throws -> [String: Data] {
        let archive = try Archive(data: workbook, accessMode: .read, pathEncoding: nil)
        var parts: [String: Data] = [:]
        for entry in archive where entry.type == .file {
            let bytes = try ZIPEntryReader.read(archive, entry: entry, maxBytes: 2 * 1024 * 1024)
            parts[entry.path] = try #require(bytes)
        }
        return parts
    }

    private static func xmlPart(_ path: String, in parts: [String: Data]) throws -> Document {
        let bytes = try #require(parts[path])
        let xml = try #require(String(data: bytes, encoding: .utf8))
        return try SwiftSoup.parse(xml, "", SwiftSoup.Parser.xmlParser())
    }
}
