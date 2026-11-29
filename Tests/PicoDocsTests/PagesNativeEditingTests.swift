import Foundation
import Testing
@testable import PicoDocs

struct PagesNativeEditingTests {
    @Test func realDocumentChangesOnlySelectedNativeBodyBytes() async throws {
        let data = try Fixture.data("sample", "pages")
        let before = try await PicoDocsEngine.editableText(for: data, filename: "sample.pages")
        let old = "END_OF_PAGES_IMPORT_FIXTURE"
        let new = "END_OF_PAGES_EXPORT_FIXTURE"
        #expect(before.contains(old))
        #expect(!before.contains("generated source DOCX"))
        let result = try await PicoDocsEngine.applyEdits([TextEdit(find: old, replace: new)], to: data, filename: "sample.pages")
        #expect(result.applied == [1])
        #expect(try PagesEditor().editableText(result.data) == before.replacingOccurrences(of: old, with: new))
        let source = try IWAEditingPackage(data)
        let edited = try IWAEditingPackage(result.data)
        #expect(Set(source.paths) == Set(edited.paths))
        for path in source.paths {
            let original = Data(try source.stream(at: path))
            var expected = original
            if path == "Index/Document.iwa" {
                let range = try #require(original.range(of: Data(old.utf8)))
                expected.replaceSubrange(range, with: new.utf8)
            }
            #expect(try Data(edited.stream(at: path)) == expected)
        }
    }

    private func fixture(smartRange: Range<Int>? = nil, trackedChangeTable: Int? = nil) -> Data {
        typealias Builder = PagesConverterTests
        let root = Builder.lengthField(4, Builder.varintField(1, 42))
        var body = Builder.lengthField(3, Array("🚀 abc abc x".utf8)) + Builder.lengthField(3, Array("y".utf8))
        if let smartRange {
            let start = Builder.varintField(1, UInt64(smartRange.lowerBound)) + Builder.lengthField(2, Builder.varintField(1, 77))
            let end = Builder.varintField(1, UInt64(smartRange.upperBound))
            body += Builder.lengthField(11, Builder.lengthField(1, start) + Builder.lengthField(1, end))
        }
        if let trackedChangeTable {
            let start = Builder.varintField(1, 3) + Builder.lengthField(2, Builder.varintField(1, 77))
            let end = Builder.varintField(1, 6)
            body += Builder.lengthField(trackedChangeTable, Builder.lengthField(1, start) + Builder.lengthField(1, end))
        }
        let unrelated = Builder.lengthField(3, Array("secret".utf8))
        let stream = Builder.makeIWAStream(objects: [
            (1, 10000, root, [42]), (42, 2001, body, []), (43, 2001, unrelated, [])
        ])
        return Builder.makeZip([(name: "Index/Document.iwa", data: Builder.snappyFrame(stream))])
    }

    @Test(arguments: [21, 22])
    func rejectsTrackedChangesBeforeExposingOrEditingBodyText(_ table: Int) throws {
        let editor = PagesEditor()
        let data = fixture(trackedChangeTable: table)
        #expect(throws: PicoDocsError.editCrossesBoundary(kind: .trackedChange)) {
            try editor.editableText(data)
        }
        #expect(throws: PicoDocsError.editCrossesBoundary(kind: .trackedChange)) {
            try editor.applyEdits([.init(find: "x", replace: "X")], to: data)
        }
    }

    @Test func smartFieldDisplayTextIsReadOnlyAndNoOpsKeepOriginalArchive() throws {
        let editor = PagesEditor()
        let data = fixture(smartRange: 7..<10)
        for edit in [TextEdit(find: "abc", replace: "DEF", replaceAll: true),
                     .init(find: "c a", replace: "C A")] {
            #expect(throws: PicoDocsError.editCrossesBoundary(kind: .field)) {
                try editor.applyEdits([edit], to: data)
            }
        }
        let result = try editor.applyEdits([.init(find: " abc ", replace: " ABC ")], to: data)
        #expect(try editor.editableText(result.data) == "🚀 ABC abc xy")
        let plain = fixture()
        let noOp = try editor.applyEdits([.init(find: "abc", replace: "abc", replaceAll: true),
                                          .init(find: "x", replace: "x")], to: plain)
        #expect(noOp.data == plain)
        #expect(noOp.applied == [2, 1])
    }

    @Test func exactBatchRulesAndStorageBoundaries() throws {
        let editor = PagesEditor()
        let data = fixture()
        #expect(try editor.editableText(data) == "🚀 abc abc xy")
        #expect(try editor.applyEdits([], to: data).data == data)
        #expect(throws: PicoDocsError.editTextAmbiguous(find: "abc", occurrences: 2)) {
            try editor.applyEdits([.init(find: "abc", replace: "DEF")], to: data)
        }
        #expect(throws: PicoDocsError.editsOverlap) {
            try editor.applyEdits([.init(find: "abc", replace: "DEF", replaceAll: true), .init(find: "bc", replace: "BC", replaceAll: true)], to: data)
        }
        for edit in [TextEdit(find: "xy", replace: "XY"), .init(find: "x", replace: "too long"),
                     .init(find: "🚀", replace: "🛶"), .init(find: "x", replace: "\n")] {
            #expect(throws: (any Error).self) { try editor.applyEdits([edit], to: data) }
        }
        #expect(throws: PicoDocsError.editTextNotFound(find: "secret")) {
            try editor.applyEdits([.init(find: "secret", replace: "public")], to: data)
        }
        let result = try editor.applyEdits([.init(find: "abc", replace: "DEF", replaceAll: true)], to: data)
        #expect(result.applied == [2])
        #expect(try editor.editableText(result.data) == "🚀 DEF DEF xy")
    }
}
