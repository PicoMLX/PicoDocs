import Foundation
import Testing

@testable import PicoDocs

struct AuthoringMasterTests {
  typealias A = Authoring
  let deck = A.Presentation([
    .init("Kitchen equipment", layout: .title, body: "A three-year purchasing decision"),
    .init("Ownership cost", layout: .section, body: "Purchase price and annual service"),
    .init(
      "Two service plans", layout: .twoColumns, body: "Compact\n$640 to buy\n$90 per year",
      second: "Pro\n$920 to buy\n$140 per year"),
    .init(
      "Recommendation",
      body:
        "Choose Compact. The three-year saving is $430, with both options meeting the daily demand."
    ),
  ])
  let master = A.PowerPointMaster(
    "Facilities & purchasing", footer: "FACILITIES     /     OFFICE EQUIPMENT")
  @Test func templates() throws {
    let req = A.Request(.potx, .presentation(deck), master: master)
    let template = try A.create(json: JSONEncoder().encode(req))
    let parts = try AuthoringParts(template)
    #expect(
      try parts.xml("[Content_Types].xml").all("Override").contains {
        $0.attributes["ContentType"]?.hasSuffix(".template.main+xml") == true
      })
    #expect(try parts.xml("ppt/slideMasters/slideMaster1.xml").all("p:sldLayoutId").count == 5)
    for (i, n) in [2, 3, 5, 4].enumerated() {
      let layout = try parts.xml("ppt/slideLayouts/slideLayout\(n).xml")
      let slide = try parts.xml("ppt/slides/slide\(i+1).xml")
      #expect(slide.all("p:ph").count == (n == 5 ? 3 : 2))
      #expect(slide.all("p:ph").map(\.attributes) == layout.all("p:ph").map(\.attributes))
      #expect(slide.all("a:xfrm").isEmpty)
      #expect(
        try parts.xml("ppt/slides/_rels/slide\(i+1).xml.rels").one("Relationship").attributes[
          "Target"] == "../slideLayouts/slideLayout\(n).xml")
    }
    let file = try A.pptx(deck, master: master)
    let appended = try A.apply(.pptx(.append(.init("Extra", body: "Content"))), to: file)
    let added = try AuthoringParts(appended)
    let last = try #require(
      added.files.keys.first {
        $0.hasPrefix("ppt/slides/_rels/s") && !$0.contains("/slide1.") && !$0.contains("/slide2.")
          && !$0.contains("/slide3.") && !$0.contains("/slide4.")
      })
    #expect(
      try added.xml(last).one("Relationship").attributes["Target"]
        == "../slideLayouts/slideLayout1.xml")
    let edited = try A.apply(
      .pptx(.masterFooter(expected: try #require(master.footer), text: "Facilities & procurement")),
      to: file)
    let updated = try AuthoringParts(edited)
    let path = "ppt/slideMasters/slideMaster1.xml"
    #expect(try updated.xml(path).one("a:t").text == "Facilities & procurement")
    for (name, data) in try AuthoringParts(file).files where name != path {
      #expect(updated.files[name] == data)
    }
    #expect(throws: (any Error).self) {
      try A.apply(.pptx(.masterFooter(expected: "stale", text: "new")), to: edited)
    }
    #if os(macOS)
      if let folder = ProcessInfo.processInfo.environment["PICODOCS_OFFICE_EXAMPLES"] {
        let url = URL(fileURLWithPath: folder)
        try file.write(to: url.appendingPathComponent("Master.pptx"))
        try template.write(to: url.appendingPathComponent("Facilities.potx"))
        try JSONEncoder().encode(req).write(to: url.appendingPathComponent("Facilities.json"))
      }
    #endif
  }
  @Test func localLogoAndValidation() throws {
    let spec = A.PowerPointMaster("Design", logo: "brand")
    #expect(throws: A.Failure.self) { try A.pptx(deck, master: spec) }
    let file = try A.pptx(deck, master: spec, assets: ["brand": .init(AuthoringTests.png)])
    #expect(
      try AuthoringParts(file).xml("ppt/slideMasters/slideMaster1.xml").all("p:pic").count == 1)
    #expect(throws: A.Failure.self) { try A.pptx(deck, master: .init(footer: "bad\nline")) }
    #expect(throws: A.Failure.self) { try A.create(.init(.pdf, .presentation(deck), master: spec)) }
  }
}
