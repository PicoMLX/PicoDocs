import Foundation
import Testing
import ZIPFoundation
@testable import PicoDocs

/// StationFieldNotes.epub was exported with Pandoc 3.8.3 from original
/// Markdown. It includes a generated title page, two chapters, a TOC, a
/// stylesheet, an external link, an italic span, and a PNG figure.
struct EPUBTextEditorTests {
    private let passage = "Record the blue marker before dusk."

    @Test func editsTheSelectedChapterAndPreservesEveryOtherResource() throws {
        let editor = EPUBTextEditor()
        let original = try Fixture.data("StationFieldNotes", "epub")
        let chapters = try editor.chapters(in: original)
        #expect(chapters.map(\.idref) == ["title_page_xhtml", "ch001_xhtml", "ch002_xhtml"])
        #expect(chapters.map(\.spineNumber) == [1, 2, 3])
        let north = try #require(chapters.dropFirst().first)
        let south = try #require(chapters.last)
        let northSpans = try editor.textSpans(in: north, of: original)
        let southSpans = try editor.textSpans(in: south, of: original)
        let selected = try #require(northSpans.first { $0.text == passage })
        let italic = try #require(northSpans.first { $0.text == "calibration legend" })
        #expect(italic.elementName == "em")
        #expect(southSpans.contains { $0.text == passage })
        #expect(!northSpans.contains { $0.text == "open the route map" || $0.text == "Blue marker" })

        let result = try editor.applyEdits([
            .init(span: selected, textEdit: .init(find: "blue marker", replace: "amber & <violet> marker")),
            .init(span: italic, textEdit: .init(find: "legend", replace: "guide")),
        ], to: original)
        #expect(result.applied == [1, 1])
        #expect(try editor.chapters(in: result.data) == chapters)
        let editedNorth = try editor.textSpans(in: north, of: result.data)
        #expect(editedNorth.contains { $0.text == "Record the amber & <violet> marker before dusk." })
        #expect(editedNorth.contains { $0.text == "calibration guide" && $0.elementName == "em" })
        #expect(try editor.textSpans(in: south, of: result.data) == southSpans)

        let before = try Self.members(original)
        let after = try Self.members(result.data)
        #expect(before.map(\.path) == after.map(\.path))
        #expect(before.map(\.compressed) == after.map(\.compressed))
        #expect(before.contains { $0.path == "EPUB/nav.xhtml" })
        #expect(before.contains { $0.path == "EPUB/media/file0.png" })
        #expect(after.first?.path == "mimetype")
        #expect(after.first?.compressed == false)
        #expect(Array(result.data.prefix(30))[28...29].elementsEqual([0, 0]))
        let changed = zip(before, after).filter { $0.data != $1.data }
        #expect(changed.map { $0.0.path } == [north.path])
        let chapter = try #require(before.first { $0.path == north.path })
        let expected = String(decoding: chapter.data, as: UTF8.self)
            .replacingOccurrences(of: "blue marker before dusk", with: "amber &amp; &lt;violet&gt; marker before dusk")
            .replacingOccurrences(of: "<em>calibration legend</em>", with: "<em>calibration guide</em>")
        #expect(after.first { $0.path == north.path }?.data == Data(expected.utf8))
    }

    @Test func rejectsAnInvalidBatchAndKeepsByteIdenticalNoOps() throws {
        let editor = EPUBTextEditor()
        let original = try Fixture.data("StationFieldNotes", "epub")
        let chapters = try editor.chapters(in: original)
        let north = try #require(chapters.dropFirst().first)
        let south = try #require(chapters.last)
        let northSpans = try editor.textSpans(in: north, of: original)
        let southSpans = try editor.textSpans(in: south, of: original)
        let northPassage = try #require(northSpans.first { $0.text == passage })
        let southPassage = try #require(southSpans.first { $0.text == passage })
        let edit = EPUBTextEditor.Edit(span: northPassage, textEdit: .init(find: "blue", replace: "amber"))
        let otherEdit = EPUBTextEditor.Edit(span: southPassage, textEdit: .init(find: "blue", replace: "green"))
        let revised = try editor.applyEdits([edit], to: original).data
        #expect(throws: EPUBTextEditor.EditError.staleSpan) {
            _ = try editor.applyEdits([otherEdit, edit], to: revised)
        }
        #expect(try editor.textSpans(in: south, of: revised) == southSpans)
        #expect(throws: EPUBTextEditor.EditError.duplicateSpan) {
            _ = try editor.applyEdits([edit, edit], to: original)
        }
        #expect(throws: PicoDocsError.editTextNotFound(find: "outside this span")) {
            _ = try editor.applyEdits([.init(span: northPassage, textEdit: .init(find: "outside this span", replace: "now"))],
                                      to: original)
        }
        #expect(throws: EPUBTextEditor.EditError.unsupportedReplacement) {
            _ = try editor.applyEdits([.init(span: northPassage, textEdit: .init(find: "blue", replace: "\u{0}"))],
                                      to: original)
        }
        let noChange = try editor.applyEdits([.init(span: northPassage, textEdit: .init(find: "blue", replace: "blue"))],
                                             to: original)
        #expect(noChange.data == original)
        #expect(noChange.applied == [1])
    }

    @Test func retainsSpinePositionsForSelectedLocalResources() throws {
        let editor = EPUBTextEditor()
        let original = try Fixture.data("StationFieldNotes", "epub")
        let oldChapters = try editor.chapters(in: original)
        let chapters = try editor.chapters(in: Self.repackage(original, changing: "EPUB/content.opf") { opf in
            opf.replacingOccurrences(of: #"idref="title_page_xhtml" linear="yes""#,
                                     with: #"idref="title_page_xhtml" linear="no""#)
                .replacingOccurrences(of: #"href="text/ch002.xhtml""#, with: #"href="text/./ch%30%30%32.xhtml""#)
        })
        #expect(chapters.map(\.spineNumber) == [2, 3])
        #expect(chapters.last == oldChapters.last)
    }

    @Test func ambiguityAndReplacementSizeAreScopedToTheSelectedSpan() throws {
        let editor = EPUBTextEditor()
        let original = try Fixture.data("StationFieldNotes", "epub")
        let repeated = "🟦 blue marker and 🟪 blue marker."
        let data = try Self.repackage(original, changing: "EPUB/text/ch002.xhtml") {
            $0.replacingOccurrences(of: passage, with: repeated)
        }
        let chapters = try editor.chapters(in: data)
        let south = try #require(chapters.last)
        let spans = try editor.textSpans(in: south, of: data)
        let span = try #require(spans.first { $0.text == repeated })
        #expect(throws: PicoDocsError.editTextAmbiguous(find: "blue", occurrences: 2)) {
            _ = try editor.applyEdits([.init(span: span, textEdit: .init(find: "blue", replace: "green"))], to: data)
        }
        #expect(throws: EPUBTextEditor.EditError.unsupportedReplacement) {
            _ = try editor.applyEdits([
                .init(span: span, textEdit: .init(find: "blue", replace: String(repeating: "x", count: 33_000), replaceAll: true)),
            ], to: data)
        }
        let edited = try editor.applyEdits([
            .init(span: span, textEdit: .init(find: "blue", replace: "green", replaceAll: true)),
        ], to: data)
        #expect(edited.applied == [2])
        #expect(try editor.textSpans(in: south, of: edited.data).contains { $0.text == "🟦 green marker and 🟪 green marker." })
    }

    @Test(arguments: ["encryption.xml", "rights.xml", "signatures.xml"])
    func rejectsOCFProtection(name: String) throws {
        let editor = EPUBTextEditor()
        let original = try Fixture.data("StationFieldNotes", "epub")
        let chapters = try editor.chapters(in: original)
        let chapter = try #require(chapters.last)
        let spans = try editor.textSpans(in: chapter, of: original)
        let span = try #require(spans.first { $0.text == passage })
        let protected = try Self.repackage(original, extra: "META-INF/\(name)")
        #expect(throws: EPUBTextEditor.EditError.unsupportedPublication) {
            _ = try editor.applyEdits([.init(span: span, textEdit: .init(find: "blue", replace: "amber"))], to: protected)
        }
    }

    @Test func rejectsAnExternalDTDWithoutChangingTheBook() throws {
        let editor = EPUBTextEditor()
        let original = try Fixture.data("StationFieldNotes", "epub")
        let chapters = try editor.chapters(in: original)
        let chapter = try #require(chapters.last)
        let spans = try editor.textSpans(in: chapter, of: original)
        let span = try #require(spans.first { $0.text == passage })
        let external = try Self.repackage(original, changing: chapter.path) {
            $0.replacingOccurrences(of: "<!DOCTYPE html>", with: #"<!DOCTYPE html SYSTEM "https://example.org/example.dtd">"#)
        }
        #expect(throws: PicoDocsError.fileCorrupted) {
            _ = try editor.applyEdits([.init(span: span, textEdit: .init(find: "blue", replace: "amber"))], to: external)
        }
    }

    private static func members(_ data: Data) throws -> [(path: String, compressed: Bool, data: Data)] {
        let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
        return try archive.map { entry in
            let bytes = try ZIPEntryReader.read(archive, entry: entry, maxBytes: 2 * 1024 * 1024)
            return (entry.path, entry.isCompressed, try #require(bytes))
        }
    }

    private static func repackage(
        _ data: Data, changing path: String? = nil, extra: String? = nil, replace: (String) -> String = { $0 }
    ) throws -> Data {
        let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
        var writer = try OOXMLPackageWriter()
        for entry in archive {
            let read = try ZIPEntryReader.read(archive, entry: entry)
            let bytes = try #require(read)
            let updated = entry.path == path ? Data(replace(String(decoding: bytes, as: UTF8.self)).utf8) : bytes
            try writer.addData(entry.path, updated, copying: entry)
        }
        if let extra { try writer.addXML(extra, "<metadata/>") }
        return try writer.data()
    }
}
