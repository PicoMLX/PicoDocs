import Foundation
import Testing
@testable import PicoDocs

struct KeynoteTextEditingTests {
    @Test func editsOneRealSlideAndPreservesEveryOtherComponent() async throws {
        let original = try Fixture.data("sample", "key")
        let editor = KeynoteTextEditor()
        let listed = try editor.textObjects(in: original)
        let title = try #require(listed.first { $0.slideID == 3586600 && $0.drawableID == 3586597 })
        #expect(title.text == "The problem")
        #expect(title.storageID == 3586589)
        let output = try editor.replacingText(in: title, with: "The dilemma", in: original)
        let inputPackage = try IWAEditingPackage(original)
        let outputPackage = try IWAEditingPackage(output)
        #expect(Set(inputPackage.paths) == Set(outputPackage.paths))
        for path in inputPackage.paths {
            let before = try inputPackage.stream(at: path)
            let after = try outputPackage.stream(at: path)
            if path == "Index/Slide.iwa" {
                let payload = try #require(IWAEditWire.objects(in: before).first { $0.identifier == title.storageID }?.payload)
                let range = try #require(IWAEditWire.fields(in: before, range: payload).first { $0.number == 3 }?.value)
                var expected = before
                expected.replaceSubrange(range, with: "The dilemma".utf8)
                #expect(after == expected)
            } else {
                #expect(after == before)
            }
        }
        let converted = try await PicoDocsEngine.convert(data: output, filename: "sample.key")
        #expect(converted.sections.contains { $0.slideNumber == 2 && $0.markdown.contains("The dilemma") })
        #expect(throws: PicoDocsError.editCrossesBoundary(kind: .object)) {
            try editor.replacingText(in: title, with: "The enigma!", in: output)
        }
        for invalid in ["short", "The problèm", "The\nproblem"] {
            #expect(throws: PicoDocsError.editCrossesBoundary(kind: .field)) {
                try editor.replacingText(in: title, with: invalid, in: original)
            }
        }
    }

    @Test func onlyAnIndependentlyOwnedDrawableCanBeEdited() throws {
        typealias Fixture = PagesConverterTests
        func ref(_ field: Int, _ id: UInt64) -> [UInt8] {
            Fixture.lengthField(field, Fixture.varintField(1, id))
        }
        let slide = Fixture.makeIWAStream(objects: [
            (100, 5, ref(7, 2), [2]),
            (2, 2011, ref(2, 3) + ref(4, 3), [3]),
            (3, 2001, Fixture.lengthField(3, Array("hello".utf8)), []),
            (4, 2001, Fixture.lengthField(3, Array("orphan".utf8)), [])
        ])
        let component = (name: "Index/Slide.iwa", data: Fixture.snappyFrame(slide))
        let editor = KeynoteTextEditor()
        let documentStream = Fixture.makeIWAStream(objects: [
            (1, 1, ref(2, 50), [50]),
            (50, 2, Fixture.lengthField(3, ref(2, 51)), [51]),
            (51, 4, ref(2, 100), [100])
        ])
        let document = (name: "Index/Document.iwa", data: Fixture.snappyFrame(documentStream))
        let orphanStream = Fixture.makeIWAStream(objects: [
            (60, 5, ref(7, 61), [61]), (61, 2011, ref(2, 62) + ref(4, 62), [62]),
            (62, 2001, Fixture.lengthField(3, Array("orphan slide".utf8)), [])
        ])
        let orphan = (name: "Index/Slide1.iwa", data: Fixture.snappyFrame(orphanStream))
        #expect(throws: PicoDocsError.documentTypeNotSupported) {
            try editor.textObjects(in: Fixture.makeZip([component]))
        }
        #expect(throws: PicoDocsError.documentTypeNotSupported) {
            try editor.textObjects(in: Fixture.makeZip([document, orphan]))
        }
        let original = Fixture.makeZip([component, document, orphan])
        let targets = try editor.textObjects(in: original)
        #expect(targets.map(\.text) == ["hello"])
        for shared in [UInt64(2), 3] {
            let other = Fixture.makeIWAStream(objects: [(10, 99, ref(2, shared), [shared])])
            let ambiguous = Fixture.makeZip([component, document, orphan, ("Index/Other.iwa", Fixture.snappyFrame(other))])
            #expect(try editor.textObjects(in: ambiguous).isEmpty)
            let target = try #require(targets.first)
            #expect(throws: PicoDocsError.editCrossesBoundary(kind: .object)) {
                try editor.replacingText(in: target, with: "world", in: ambiguous)
            }
        }
    }
}
