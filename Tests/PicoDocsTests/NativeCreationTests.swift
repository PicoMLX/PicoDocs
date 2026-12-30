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
