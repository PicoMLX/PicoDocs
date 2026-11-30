import Foundation
import Testing
@testable import PicoDocs

struct NumbersLegacyStorageTests {
    private typealias B = PagesConverterTests
    private typealias T = NumbersTraversalReviewTests

    @Test func importsTablesInTikaNumbers2013Fixture() async throws {
        let data = try Fixture.corpusData("tika/testNumbers2013.numbers")
        let result = try await PicoDocsEngine.convert(data: data, filename: "testNumbers2013.numbers")

        #expect(result.sections.map(\.sheetName) == ["Checking", "Second sheet"])
        let checking = try #require(result.sections.first)
        for text in ["Category", "Description", "Balance", "Paycheck", "Groceries"] {
            #expect(checking.markdown.contains(text))
        }
    }

    @Test func prefersModernStorageWhenBothRepresentationsExist() async throws {
        let legacy = Self.legacy(fields: 0x10, kind: 3, value: Self.word(1))
        let modern = NumbersTypedCellReviewTests.cell(3, Self.word(2), fields: 0x08)
        let row = B.lengthField(3, legacy) + B.lengthField(4, [0, 0])
            + B.varintField(5, 5) + B.lengthField(6, modern) + B.lengthField(7, [0, 0])
        let result = try await Self.convert(row: row, strings: T.strings(["Legacy", "Modern"]))

        #expect(result.markdown().contains("| Modern |"))
        #expect(!result.markdown().contains("Legacy"))
    }

    @Test func readsLegacyNumbersAndDatesWithWideOffsets() async throws {
        let amount = Self.legacy(
            fields: 0x24, kind: 2,
            value: Self.word(7) + NumbersTypedCellReviewTests.double(-19.75)
        )
        let date = Self.legacy(
            fields: 0x44, kind: 5,
            value: Self.word(8) + NumbersTypedCellReviewTests.double(86_400 + 34_200)
        )
        let row = B.lengthField(3, amount + date) + B.lengthField(4, [0, 0, 6, 0])
            + B.varintField(5, 4) + B.varintField(8, 1)
        let result = try await Self.convert(row: row)

        #expect(result.markdown().contains("| -19.75 | 2001-01-02T09:30:00 |"))
    }

    @Test func invalidLegacyRecordsKeepAdjacentCellsReadable() async throws {
        let withoutKey = Self.legacy(fields: 0x10, kind: 3, value: [])
        let intact = Self.legacy(fields: 0x10, kind: 3, value: Self.word(1))
        let row = B.lengthField(3, withoutKey + intact) + B.lengthField(4, [0, 0, 12, 0, 0xfe, 0xff])
            + B.varintField(5, 4)
        // The next record's first four bytes look like key 772 if an earlier
        // truncated record is allowed to read across its declared boundary.
        let adjacentKey = B.varintField(1, 772) + B.lengthField(3, Array("Adjacent key".utf8))
        let strings = T.strings(["Intact"]) + B.lengthField(3, adjacentKey)
        let result = try await Self.convert(row: row, strings: strings)

        #expect(result.markdown().contains("|  | Intact |  |"))
        #expect(!result.markdown().contains("Adjacent key"))
    }

    private static func legacy(fields: UInt32, kind: UInt8, value: [UInt8]) -> [UInt8] {
        [4, kind, 0, 0] + word(fields) + [0, 0, 0, 0] + value
    }

    private static func word(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
    }

    private static func convert(row: [UInt8], strings: [UInt8] = []) async throws -> ConverterResult {
        let tile = B.lengthField(5, B.varintField(1, 0) + row)
        let objects: [T.O] = [(20, 6001, [], [21, 23]), (21, 6002, tile, []), (23, 6005, strings, [])]
        return try await PicoDocsEngine.convert(data: T.workbook(objects, drawables: [20]), filename: "legacy.numbers")
    }
}
