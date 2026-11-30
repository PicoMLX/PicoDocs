import Testing
@testable import PicoDocs

struct NumbersSheetJSTests {
    @Test func importsSheetJSTableOnItsOwningSheet() async throws {
        let data = try Fixture.corpusData("numbers-parser/issue-18.numbers")
        let result = try await PicoDocsEngine.convert(data: data, filename: "issue-18.numbers")

        #expect(result.sections.map(\.sheetName) == ["Sheet 1"])
        let sheet = try #require(result.sections.first)
        #expect(sheet.markdown.contains("| SheetJS |"))
    }
}
