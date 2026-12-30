import Foundation
import Testing

@testable import PicoDocs

struct AuthoringLayoutTests {
  typealias A = Authoring
  static let gallery = A.Slide(
    "Equipment and supplies", layout: .gallery, notes: "Ask for samples.",
    entries: [
      .init("The machine", detail: "Check service access and fit.", image: "unit"),
      .init("The coffee", detail: "Compare whole beans in a blind tasting.", image: "coffee"),
    ])
  static let deck = A.Presentation([
    .init(
      "The purchasing decision", layout: .agenda,
      entries: [
        .init("Costs", detail: "Compare three years of ownership."),
        .init("Equipment", detail: "Confirm counter space and access."),
        .init("Trial", detail: "Measure queues and cleaning time."),
        .init("Approval", detail: "Obtain a written service quote."),
      ]),
    .init(
      "Why choose bean-to-cup?", layout: .metrics,
      entries: [
        .init("Less than pods", detail: "Over three years at our current volume.", value: "$3,740"),
        .init("Cups a day", detail: "Based on 250 working days a year.", value: "24"),
        .init("Trial period", detail: "Test before committing to a purchase.", value: "2 weeks"),
      ]),
    gallery,
    .init(
      "A two-week trial", layout: .timeline,
      entries: [
        .init("Install", detail: "Confirm clearance and train the team.", value: "Day 1"),
        .init("Observe", detail: "Record usage and wait times at peak hours.", value: "Days 2–6"),
        .init("Review", detail: "Compare labor and supplies against estimates.", value: "Days 7–9"),
        .init("Decide", detail: "Approve the order or return the trial unit.", value: "Day 10"),
      ]),
    .init(
      "Facilities  /  Decision rule", layout: .quote,
      body: "Order only if the savings survive the morning rush.",
      image: .init("unit", fit: .cover)),
  ])
  static let assets: A.Assets = [
    "unit": .init(AuthoringTests.png, alt: "Unit"),
    "coffee": .init(AuthoringTests.png, alt: "Beans"),
  ]

  @Test func galleryReferencesAndEdits() throws {
    let request = try JSONEncoder().encode(A.Request(.pptx, .presentation(Self.deck)))
    let data = try A.create(json: request, assets: Self.assets)
    let parts = try AuthoringParts(data)
    #expect(parts.files.keys.filter { $0.hasPrefix("ppt/media/") }.count == 2)
    let xml = try parts.xml("ppt/slides/slide3.xml")
    let refs = xml.all("a:blip").compactMap { $0.attributes["r:embed"] }
    #expect(Set(refs).count == 2)
    let rels = try parts.xml("ppt/slides/_rels/slide3.xml.rels").all("Relationship")
    for ref in refs {
      #expect(rels.filter { $0.attributes["Id"] == ref }.count == 1)
    }
    let edited = try A.apply(
      .pptx(.replacePicture(slide: 3, number: 2, asset: "new")), to: data,
      assets: ["new": .init(AuthoringTests.png, alt: "Updated")])
    let changed = try AuthoringParts(edited).xml("ppt/slides/slide3.xml")
    #expect(changed.all("p:cNvPr").compactMap { $0.attributes["descr"] } == ["Unit", "Updated"])
    #expect(changed.all("a:blip").first?.attributes["r:embed"] == refs.first)
    let runs = try PowerPointTextEditor().textRuns(in: edited)
    #expect(runs.contains { $0.text == "$3,740" })
    #expect(runs.contains { $0.text == "Observe" })
    let appended = try A.apply(.pptx(.append(Self.gallery)), to: data, assets: Self.assets)
    let extra = try AuthoringParts(appended)
    let path = try #require(
      extra.files.keys.first { $0.hasPrefix("ppt/slides/s") && !$0.hasPrefix("ppt/slides/slide") })
    let links = try extra.xml(PowerPointTextEditor.rels(path)).all("Relationship")
    #expect(links.filter { refs.contains($0.attributes["Id"] ?? "") }.count == 2)
  }

  @Test func invalidCombinations() throws {
    for slide in [
      A.Slide("No data", layout: .metrics),
      .init("Missing value", layout: .metrics, entries: [.init("A"), .init("B")]),
      .init("Mixed", layout: .agenda, body: "Trailing", entries: [.init("A"), .init("B")]),
      .init("Too many", layout: .timeline, entries: Array(repeating: .init("X"), count: 6)),
      .init(
        "Missing asset", layout: .gallery,
        entries: [.init("A", image: "a"), .init("B", image: "b")]),
      .init("Overflow", layout: .quote, body: String(repeating: "長", count: 3000)),
    ] {
      #expect(throws: A.Failure.self) { try A.pptx(.init([slide])) }
    }
  }

  #if os(macOS)
    @Test func layoutExamples() throws {
      let assets: A.Assets = [
        "unit": .init(try AuthoringExample().illustration(wide: false), alt: "Espresso machine"),
        "coffee": .init(try AuthoringExample().illustration(wide: true), alt: "Coffee supplies"),
      ]
      let outputs = try [
        "Layouts.pptx": A.pptx(Self.deck, assets: assets),
        "Layouts.pdf": A.pdf(presentation: Self.deck, assets: assets),
        "Layouts.keyx": A.keyx(Self.deck, assets: assets),
        "Layouts.json": JSONEncoder().encode(A.Request(.pptx, .presentation(Self.deck))),
      ]
      if let folder = ProcessInfo.processInfo.environment["PICODOCS_OFFICE_EXAMPLES"] {
        for (name, bytes) in outputs {
          try bytes.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
        }
        for (key, asset) in assets {
          try asset.data.write(
            to: URL(fileURLWithPath: folder).appendingPathComponent(key + ".png"))
        }
      }
    }
  #endif
}
