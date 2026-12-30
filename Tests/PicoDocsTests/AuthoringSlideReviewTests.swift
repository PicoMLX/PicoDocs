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
