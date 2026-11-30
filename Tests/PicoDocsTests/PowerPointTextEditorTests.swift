import Foundation
import Testing
import ZIPFoundation
@testable import PicoDocs

/// RepeatedForecast.pptx is an original two-slide fixture written by
/// LibreOffice Impress 26.8 using its PowerPoint 2007 XML export filter.
/// It contains repeated titles, separate bold and italic runs, a picture,
/// and an independent speaker note on each slide.
struct PowerPointTextEditorTests {
    @Test func editsOnlyTheAddressedCopyOfARepeatedTitle() throws {
        let original = try Fixture.data("RepeatedForecast", "pptx")
        let editor = PowerPointTextEditor()
        let runs = try editor.textRuns(in: original)
        let repeated = runs.filter { $0.text == "Forecast" }
        #expect(repeated.map(\.slideNumber) == [1, 2])
        #expect(Set(repeated.map(\.slideID)).count == 2)
        let chosen = try #require(repeated.last)

        let edited = try editor.applyEdits([.init(run: chosen, replacement: "Revised & approved")], to: original)
        let reopened = try editor.textRuns(in: edited)
        #expect(reopened.filter { $0.text == "Forecast" }.map(\.slideNumber) == [1])
        #expect(reopened.filter { $0.text == "Revised & approved" }.map(\.slideID) == [chosen.slideID])

        let before = try Self.parts(original)
        let after = try Self.parts(edited)
        #expect(Set(before.keys) == Set(after.keys))
        #expect(Set(before.keys.filter { before[$0] != after[$0] }) == ["ppt/slides/slide2.xml"])
        #expect(before["ppt/notesSlides/notesSlide2.xml"] != nil)
        #expect(before["ppt/media/image1.png"] != nil)
        let slide = try #require(before["ppt/slides/slide2.xml"])
        let expected = String(decoding: slide, as: UTF8.self)
            .replacingOccurrences(of: "<a:t>Forecast</a:t>", with: "<a:t>Revised &amp; approved</a:t>")
        #expect(after["ppt/slides/slide2.xml"] == Data(expected.utf8))
    }

    @Test func preservesOtherRunsAndFormattingWithinAShape() throws {
        let original = try Fixture.data("RepeatedForecast", "pptx")
        let editor = PowerPointTextEditor()
        let runs = try editor.textRuns(in: original)
        let italic = try #require(runs.first { $0.slideNumber == 1 && $0.text == "Keep italic" })
        #expect(italic.runNumber == 3)
        let data = try editor.applyEdits([.init(run: italic, replacement: " Change italic ")], to: original)
        let revised = try editor.textRuns(in: data)
        #expect(revised.filter { $0.slideID == italic.slideID && $0.shapeID == italic.shapeID }.map(\.text)
                    == ["Keep bold", " ", " Change italic "])

        let before = try Self.parts(original)
        let after = try Self.parts(data)
        let slide = try #require(before["ppt/slides/slide1.xml"])
        let expected = String(decoding: slide, as: UTF8.self)
            .replacingOccurrences(of: "<a:t>Keep italic</a:t>", with: #"<a:t xml:space="preserve"> Change italic </a:t>"#)
        #expect(after["ppt/slides/slide1.xml"] == Data(expected.utf8))
    }

    @Test func rejectsStaleDuplicateAndUnsupportedEditsAtomically() throws {
        let original = try Fixture.data("RepeatedForecast", "pptx")
        let editor = PowerPointTextEditor()
        let titles = try editor.textRuns(in: original).filter { $0.text == "Forecast" }
        let first = try #require(titles.first)
        let second = try #require(titles.last)
        let firstEdit = PowerPointTextEditor.Edit(run: first, replacement: "Review")
        let secondEdit = PowerPointTextEditor.Edit(run: second, replacement: "Approved")
        let revised = try editor.applyEdits([secondEdit], to: original)
        #expect(throws: PowerPointTextEditor.EditError.staleRun) {
            _ = try editor.applyEdits([firstEdit, secondEdit], to: revised)
        }
        let revisedRuns = try editor.textRuns(in: revised)
        #expect(revisedRuns.first { $0.slideID == first.slideID && $0.shapeID == first.shapeID }?.text == "Forecast")
        #expect(throws: PowerPointTextEditor.EditError.duplicateRun) {
            _ = try editor.applyEdits([firstEdit, firstEdit], to: original)
        }
        #expect(throws: PowerPointTextEditor.EditError.unsupportedReplacement) {
            _ = try editor.applyEdits([firstEdit, .init(run: second, replacement: "Split\nrun")], to: original)
        }
        #expect(try editor.applyEdits([.init(run: second, replacement: second.text)], to: original) == original)
    }

    @Test func refusesShapeIDsWithMultipleOwners() throws {
        let original = try Fixture.data("RepeatedForecast", "pptx")
        let editor = PowerPointTextEditor()
        let runs = try editor.textRuns(in: original)
        let title = try #require(runs.first { $0.slideNumber == 2 && $0.shapeName == "Title" })
        let body = try #require(runs.first { $0.slideNumber == 2 && $0.shapeName == "Body" })
        var parts = try Self.parts(original)
        let path = "ppt/slides/slide2.xml"
        let slide = try #require(parts[path])
        let xml = String(decoding: slide, as: UTF8.self).replacingOccurrences(
            of: "<p:cNvPr id=\"\(body.shapeID)\" name=\"Body\"",
            with: "<p:cNvPr id=\"\(title.shapeID)\" name=\"Body\""
        )
        #expect(Data(xml.utf8) != slide)
        parts[path] = Data(xml.utf8)
        let ambiguous = PagesConverterTests.makeZip(parts.map { (name: $0.key, data: Array($0.value)) })
        #expect(try editor.textRuns(in: ambiguous).allSatisfy { $0.slideNumber == 1 })
        #expect(throws: PowerPointTextEditor.EditError.staleRun) {
            _ = try editor.applyEdits([.init(run: title, replacement: "Revised")], to: ambiguous)
        }
    }

    @Test(arguments: ["paragraph", "listLevel", "presentation"])
    func excludesParagraphsWithInheritedHyperlinkActions(source: String) throws {
        let original = try Fixture.data("RepeatedForecast", "pptx")
        let editor = PowerPointTextEditor()
        let originalRuns = try editor.textRuns(in: original)
        let title = try #require(originalRuns.first { $0.slideNumber == 2 && $0.shapeName == "Title" })
        var parts = try Self.parts(original)
        let path = source == "presentation" ? "ppt/presentation.xml" : "ppt/slides/slide2.xml"
        let contents = try #require(parts[path])
        var xml = String(decoding: contents, as: UTF8.self)
        let markup: (needle: String, replacement: String)
        switch source {
        case "paragraph":
            markup = ("<a:pPr></a:pPr>",
                      #"<a:pPr><a:defRPr><a:hlinkMouseOver action="ppaction://hlinkshowjump?jump=nextslide"/></a:defRPr></a:pPr>"#)
        case "listLevel":
            markup = ("</a:bodyPr>",
                      #"</a:bodyPr><a:lstStyle><a:lvl1pPr><a:defRPr><a:hlinkClick action="ppaction://hlinkshowjump?jump=nextslide"/></a:defRPr></a:lvl1pPr></a:lstStyle>"#)
        default:
            markup = ("</p:presentation>",
                      #"<p:defaultTextStyle><a:defPPr><a:defRPr><a:hlinkClick action="ppaction://hlinkshowjump?jump=nextslide"/></a:defRPr></a:defPPr></p:defaultTextStyle></p:presentation>"#)
        }
        let insert = try #require(xml.range(of: markup.needle))
        xml.replaceSubrange(insert, with: markup.replacement)
        parts[path] = Data(xml.utf8)
        let linked = PagesConverterTests.makeZip(parts.map { (name: $0.key, data: Array($0.value)) })
        let runs = try editor.textRuns(in: linked)
        #expect(!runs.contains(title))
        if source != "presentation" {
            #expect(runs.contains { $0.slideNumber == 2 && $0.shapeName == "Body" && $0.text == "Keep bold" })
            #expect(runs.contains { $0.slideNumber == 1 && $0.text == "Forecast" })
        }
        #expect(throws: PowerPointTextEditor.EditError.staleRun) {
            _ = try editor.applyEdits([.init(run: title, replacement: "Revised")], to: linked)
        }
    }

    private static func parts(_ data: Data) throws -> [String: Data] {
        let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
        var result: [String: Data] = [:]
        for entry in archive where entry.type == .file {
            let bytes = try ZIPEntryReader.read(archive, entry: entry, maxBytes: 2 * 1024 * 1024)
            result[entry.path] = try #require(bytes)
        }
        return result
    }
}
