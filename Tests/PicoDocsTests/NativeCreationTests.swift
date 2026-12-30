import Foundation
import Testing

@testable import PicoDocs

struct NativeCreationTests {
  typealias A = Authoring
  static func sample(_ data: Data, _ name: String) throws {
    #if os(macOS)
      if let folder = ProcessInfo.processInfo.environment["PICODOCS_NATIVE_EXAMPLES"] {
        try data.write(
          to: URL(fileURLWithPath: folder).appendingPathComponent(name), options: .atomic)
      }
    #endif
  }

  @Test func pages() async throws {
    let input = """
      # Office coffee service

      Approve a two-week trial of a **bean-to-cup machine**. Set a $1,750 purchase ceiling.

      ## Three-year cost

      At 24 cups a day over 250 workdays a year, the standard machine costs $8,020. Pods cost $11,760 over the same period.

      ## Before ordering

      - Measure queues and daily cleaning time.
      - Confirm service coverage and obtain a written quote.

      Illustrative USD estimates for the facilities team.
      """
    let result = try A.create(.init(.pages, .markdown(input)))
    try Self.sample(result, "Recommendation.pages")
    let original = try PagesEditor().editableText(result)
    #expect(original.contains("bean-to-cup machine"))
    let edited = try A.apply(
      .native([.pages(find: "facilities team", replacement: "équipe ☕ 東京")]), to: result)
    let imported = try await PicoDocsEngine.convert(data: edited, filename: "Report.pages")
    #expect(imported.markdown().contains("équipe ☕ 東京"))
    #expect(try PagesEditor().editableText(A.pages(.init([]))).isEmpty)
    #expect(throws: A.Failure.self) { try A.pages(.init([.image("photo")])) }
  }
}

extension NativeCreationTests {
  @Test func numbers() throws {
    let book = A.Workbook([
      .init(
        "Comparison",
        rows: [
          [.text("Option"), .text("Purchase USD"), .text("3 years USD"), .text("Trial")],
          [.text("Pods"), .number(480), .number(11760), .boolean(false)],
          [.text("Bean-to-cup"), .number(1750), .number(8020), .boolean(true)],
          [.text("Premium"), .number(2750), .number(9110), .boolean(false)],
        ], table: true)
    ])
    let file = try A.create(.init(.numbers, .workbook(book)))
    try Self.sample(file, "Costs.numbers")
    let editor = NumbersCellEditor()
    let table = try #require(try editor.tables(in: file).first)
    let edited = try A.editNative(
      [
        .numbers(
          sheet: "Comparison", table: table.name, row: 2, column: 1, expected: .text("Pods"),
          value: .text("Café ☕")),
        .numbers(
          sheet: "Comparison", table: table.name, row: 3, column: 2, expected: .number(1750),
          value: .number(1799.25)),
        .numbers(
          sheet: "Comparison", table: table.name, row: 3, column: 4, expected: .boolean(true),
          value: .boolean(false)),
      ], in: file)
    #expect(
      try editor.value(
        at: .init(sheetID: table.sheetID, modelID: table.modelID, row: 3, column: 2), in: edited)
        == .number(1799.25))
    #expect(
      try editor.value(
        at: .init(sheetID: table.sheetID, modelID: table.modelID, row: 2, column: 1), in: edited)
        == .text("Café ☕"))
    #expect(try editor.tables(in: A.numbers(.init([]))).count == 1)
    #expect(throws: A.Failure.self) {
      try A.numbers(.init([.init("Test", rows: [[.formula("A1", cached: 1)]])]))
    }
  }
}

extension NativeCreationTests {
  @Test func independentPackages() async throws {
    let ids = try await withThrowingTaskGroup(of: String.self) { group in
      for i in 0..<6 {
        group.addTask {
          let data = try A.create(.init(.pages, .markdown("Request \(i)")))
          let parts = try AuthoringParts(data)
          let meta = try #require(parts.files["Metadata/Properties.plist"])
          let props = try #require(
            PropertyListSerialization.propertyList(from: meta, format: nil) as? [String: Any])
          let version = try #require(props["versionUUID"] as? String)
          let bytes = try IWAEditingPackage(data).stream(at: NativeWriter.metadata)
          let record = try #require(try IWAEditWire.objects(in: bytes).first { $0.type == 11006 })
          let payload = Array(bytes[record.payload])
          let identifier = try #require(try NativeWriter.values(2, in: payload).first)
          #expect(try NativeWriter.values(2, in: identifier) == [Array(version.utf8)])
          #expect(try PagesEditor().editableText(data) == "Request \(i)")
          return try #require(props["documentUUID"] as? String)
        }
      }
      var values = Set<String>()
      for try await id in group { values.insert(id) }
      return values
    }
    #expect(ids.count == 6)
  }
}

extension NativeCreationTests {
  @Test func keynote() async throws {
    let deck = A.Presentation([
      .init(
        "Office coffee service", body: "24 cups per workday\nThree years of service",
        notes: "Prices are illustrative."),
      .init(
        "Choose bean-to-cup",
        body: "Equipment ceiling of $1,750\nThree-year savings of $3,740 over pods",
        notes: "Compare the quotation to the budget."),
      .init(
        "Run a two-week trial", body: "Track cleaning time and queues\nConfirm service coverage",
        notes: "Ask Facilities to obtain a written quote."),
    ])
    let data = try A.create(json: JSONEncoder().encode(A.Request(.key, .presentation(deck))))
    try Self.sample(data, "Decision.key")
    let editor = KeynoteTextEditor(experimentalUnicode: true)
    let objects = try editor.textObjects(in: data)
    #expect(objects.map(\.text) == deck.slides.map(\.title))
    let label = try #require(objects.last)
    let result = try editor.replacingText(in: label, with: "試用期間 ☕", in: data)
    let parsed = try await PicoDocsEngine.convert(data: result, filename: "Deck.key")
    #expect(parsed.markdown().contains("試用期間 ☕"))
    #expect(parsed.markdown().contains("Confirm service coverage"))
    #expect(try editor.textObjects(in: result).first?.text == deck.slides.first?.title)
    #expect(throws: A.Failure.self) {
      try A.keynote(.init([.init("Picture", image: .init("hero"))]))
    }
  }
}

extension NativeCreationTests {
  @Test func markdownMarkers() throws {
    let markdown = "# Tasks\n\n- Review\n- Sign"
    let key = try A.Presentation(markdown: markdown, nativeBullets: true)
    #expect(key.slides.first?.body == "Review\nSign")
    let office = try A.Presentation(markdown: markdown)
    #expect(office.slides.first?.body == "• Review\n• Sign")
    let ordered = try A.Presentation(markdown: "# Steps\n\n5. Review\n6. Sign")
    #expect(ordered.slides.first?.body == "5. Review\n6. Sign")
  }

  @Test func nativeRequests() async throws {
    let data = try A.create(.init(.key, .markdown("# Café ☕\n\n東京\n\n---\n\n# Conclusion\n\nFin")))
    let result = try await PicoDocsEngine.convert(data: data, filename: "Demo.key")
    #expect(result.markdown().contains("Café ☕"))
    #expect(result.markdown().contains("東京"))
    #expect(result.markdown().contains("Conclusion"))
    let blank = try A.keynote(.init([]))
    let archive = try AuthoringParts(blank)
    #expect(archive.files.keys.filter { $0.hasPrefix("Index/Slide-") }.count == 1)
    #expect(!archive.files.keys.contains { $0.hasPrefix("preview") })
    let table = try A.create(
      .init(.numbers, .markdown("| City | Cost |\n| --- | --- |\n| 東京 | 10 |")))
    let imported = try await PicoDocsEngine.convert(data: table, filename: "Demo.numbers")
    #expect(imported.markdown().contains("東京"))
    #expect(throws: A.Failure.self) {
      try A.keynote(.init(Array(repeating: .init("Too many"), count: 101)))
    }
  }
}
