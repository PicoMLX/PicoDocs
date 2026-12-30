import Foundation
import Testing

@testable import PicoDocs

struct AuthoringKeynoteImageTests {
  typealias A = Authoring
  typealias Object = [String: Any]

  private func images(_ file: Data, slide: Int) throws -> [Object] {
    let bytes = try #require(try AuthoringParts(file).files["main.json"])
    let root = try #require(try JSONSerialization.jsonObject(with: bytes) as? Object)
    let slides = try #require(root["slides"] as? [Object])
    let contents = try #require(slides[slide - 1]["contents"] as? [Object])
    return contents.compactMap { ($0["object"] as? Object)?["image"] as? Object }
  }

  private func name(_ image: Object) throws -> String {
    let resource = try #require(image["resource"] as? Object)
    let ref = try #require(resource["indirect"] as? Object)
    return try #require(ref["filename"] as? String)
  }

  @Test func markdownSlideBoundaries() throws {
    let deck = try A.Presentation(markdown: """
      # One

      ---

      # Two

      ```
      ---
      ```

      ---

      Three

      ---
      """)
    #expect(deck.slides.map(\.title) == ["One", "Two", ""])
    #expect(deck.slides.map(\.body) == ["", "---", "Three"])
  }

  @Test func sharedImageAndMarkdown() throws {
    let capability = try #require(A.capabilities.first { $0.format == .keyx })
    #expect(capability.create.contains("markdown") && capability.edit.contains("replacePicture"))
    let request = A.Request(
      .keyx, .markdown("# Café\n\n![A](shared)\n\n---\n\n# Detail\n\n![B](shared)"))
    let data = AuthoringTests.png
    let deck = try A.create(
      json: JSONEncoder().encode(request), assets: ["shared": .init(data, alt: "Old")])
    let edit = A.Edit.keyx(.replacePicture(slide: 1, number: 1, asset: "new"))
    let json = try JSONEncoder().encode(edit)
    let changed = try A.apply(
      JSONDecoder().decode(A.Edit.self, from: json), to: deck,
      assets: ["new": .init(data, alt: "New ☕")])
    let first = try #require(images(changed, slide: 1).first)
    let second = try #require(images(changed, slide: 2).first)
    #expect(first["description"] as? String == "New ☕")
    #expect(second["description"] as? String == "Old")
    #expect(try name(first) != name(second))
    #expect(try name(second) == name(#require(images(deck, slide: 1).first)))
    let files = try AuthoringParts(changed).files
    #expect(try files["Data/" + name(first)] == data)
    #expect(try files["Data/" + name(second)] == data)
    #expect(first["mask"] != nil)
    let again = try A.apply(edit, to: changed, assets: ["new": .init(data)])
    #expect(try images(again, slide: 1).first?["description"] as? String == "New ☕")
  }

  @Test func addAndValidate() throws {
    let deck = try A.keyx(.init([.init("Hello", notes: "Keep notes")]))
    let assets: A.Assets = ["a": .init(AuthoringTests.png)]
    let file = try A.editKeyx(
      .picture(slide: 1, image: .init("a", frame: .init(10, 80, 200, 100))),
      in: deck, assets: assets)
    let image = try #require(images(file, slide: 1).first)
    let geometry = try #require(image["geometry"] as? Object)
    let size = try #require(geometry["size"] as? Object)
    let position = try #require(geometry["position"] as? Object)
    #expect(size["width"] as? Double == 100 && position["x"] as? Double == 60)
    #expect(try AuthoringTests.part(file, "main.json").contains("Keep notes"))
    for edit in [
      A.KeynoteEdit.picture(slide: 0, image: .init("a")),
      .picture(slide: 1, image: .init("a")),
      .picture(slide: 1, image: .init("a", frame: .init(900, 0, 100, 40))),
      .replacePicture(slide: 1, number: 0, asset: "a"),
      .replacePicture(slide: 1, number: 2, asset: "a"),
      .replacePicture(slide: 1, number: 1, asset: "https://invalid"),
    ] {
      #expect(throws: A.Failure.self) { try A.editKeyx(edit, in: file, assets: assets) }
    }
  }

  #if os(macOS)
    @Test func changedAspectRatio() throws {
      let original = try AuthoringExample().illustration(wide: true)
      let new = try AuthoringExample().illustration(wide: false)
      let source = try A.create(
        .init(.keyx, .markdown("# Service options\n\n![Machine](wide)\n\n---\n\n# Trial")),
        assets: ["wide": .init(original)])
      let assets: A.Assets = ["new": .init(new, alt: "Machine")]
      let replaced = try A.editKeyx(
        .replacePicture(slide: 1, number: 1, asset: "new"), in: source, assets: assets)
      let file = try A.editKeyx(
        .picture(slide: 2, image: .init("new", frame: .init(280, 150, 400, 350))),
        in: replaced, assets: assets)
      let first = try #require(images(file, slide: 1).first)
      #expect(try AuthoringParts(file).files["Data/" + name(first)] == new)
      let mask = try #require(first["mask"] as? Object)
      let originalMask = try #require(images(source, slide: 1).first?["mask"] as? Object)
      #expect(NSDictionary(dictionary: mask).isEqual(to: originalMask))
      if let folder = ProcessInfo.processInfo.environment["PICODOCS_SAMPLE_DIRECTORY"] {
        try file.write(to: URL(fileURLWithPath: folder).appendingPathComponent("Image-edits.keyx"))
      }
    }
  #endif
}
