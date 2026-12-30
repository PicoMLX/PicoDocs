import Foundation
import Testing
@testable import PicoDocs

struct AuthoringSlideReviewTests {
    @Test(arguments: [true, false])
    func updateImageDescription(_ hasDescription: Bool) throws {
        let deck = try Authoring.pptx(.init([.init("Test", image: .init("old"))]),
            assets: ["old": .init(AuthoringTests.png, alt: "Old product")])
        let path = "ppt/slides/slide1.xml"
        var parts = try AuthoringParts(deck)
        if !hasDescription {
            let xml = try AuthoringTests.part(deck, path)
            parts.files[path] = Data(xml.replacingOccurrences(of: " descr=\"Old product\"", with: "").utf8)
        }
        let alt = "New & \"improved\" ☕"
        let updated = try PowerPointTextEditor().applying(.replacePicture(slide: 1, number: 1, asset: "new"),
            to: parts.data(), assets: ["new": .init(AuthoringTests.png, alt: alt)])
        let xml = try AuthoringParts(updated).xml(path)
        let picture = try xml.one("p:pic")
        #expect(try xml.one("p:cNvPr", in: picture).attributes["descr"] == alt)
    }

    @Test func rejectsOverlappingMatches() throws {
        let deck = try Authoring.pptx(.init([.init("aaa")]))
        let editor = PowerPointTextEditor()
        let run = try #require(editor.textRuns(in: deck).first)
        #expect(throws: PowerPointTextEditor.EditError.staleRun) {
            try editor.applying(.replace(slide: 1, shape: run.shapeID, paragraph: run.paragraphNumber,
                find: "aa", with: "xy"), to: deck)
        }
    }
}

extension AuthoringSlideReviewTests {
    private func modifiedDeck(_ old: String, _ new: String) throws -> Data {
        let source = try Authoring.pptx(.init([.init("One")]))
        let path = "ppt/slides/slide1.xml"
        var parts = try AuthoringParts(source)
        let xml = try AuthoringTests.part(source, path)
        try #require(xml.contains(old))
        parts.files[path] = Data(xml.replacingOccurrences(of: old, with: new).utf8)
        return try parts.data()
    }

    @Test func restrictBoundaryChecksToMatchedRuns() throws {
        let data = try modifiedDeck("<a:t>One</a:t>", "<a:t>One</a:t></a:r><a:br/><a:r><a:t>Two</a:t>")
        let editor = PowerPointTextEditor()
        let run = try #require(editor.textRuns(in: data).first { $0.text == "One" })
        func replace(_ find: String) throws -> Data {
            try editor.applying(.replace(slide: 1, shape: run.shapeID, paragraph: run.paragraphNumber,
                                          find: find, with: "First"), to: data)
        }
        let result = try replace("One")
        #expect(try editor.textRuns(in: result).map(\.text) == ["First", "Two"])
        #expect(try AuthoringTests.part(result, "ppt/slides/slide1.xml").contains("<a:br/>"))
        #expect(throws: (any Error).self) { try replace("OneTwo") }
    }

    @Test func insertBeforeShapeTreeExtensions() throws {
        let data = try modifiedDeck("</p:spTree>", "<p:extLst/></p:spTree>")
        let result = try PowerPointTextEditor().applying(
            .picture(slide: 1, image: .init("a", frame: .init(10,10,20,20))),
            to: data, assets: ["a": .init(AuthoringTests.png)])
        let xml = try AuthoringTests.part(result, "ppt/slides/slide1.xml")
        #expect(xml.contains("</p:pic><p:extLst/></p:spTree>"))
    }
}
