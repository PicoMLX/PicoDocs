#if os(macOS)
  import PDFKit
  import CoreGraphics
  import ImageIO
  import Foundation
  import Testing
  import PicoDocs

  /// Reproducible offline example. The caller can optionally retain the generated files.
  struct AuthoringExample {
    typealias A = Authoring
    // Original vector illustration rendered locally to a standalone PNG asset.
    func illustration(wide: Bool) throws -> Data {
      let w = wide ? 1350 : 810
      let h = wide ? 540 : 1080
      let ctx = try #require(
        CGContext(
          data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
      ctx.scaleBy(x: 1, y: -1)
      ctx.translateBy(x: 0, y: -CGFloat(h))
      func color(_ rgb: Int) -> CGColor {
        CGColor(
          red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
          blue: Double(rgb & 255) / 255, alpha: 1)
      }
      func box(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double, _ c: Int) {
        ctx.setFillColor(color(c))
        ctx.addPath(
          CGPath(
            roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r,
            transform: nil))
        ctx.fillPath()
      }
      func oval(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ c: Int) {
        ctx.setFillColor(color(c))
        ctx.fillEllipse(in: CGRect(x: x, y: y, width: w, height: h))
      }
      let ink = 0x103C35
      let paper = 0xFFFCF5
      let orange = 0xD56538
      let mint = 0x9ABBB0
      box(0, 0, 1400, 1100, 0, 0xE8DCC1)
      if wide {
        ctx.translateBy(x: 385, y: -36)
        ctx.scaleBy(x: 0.65, y: 0.65)
      }
      oval(-55, 10, 920, 920, 0xE6A359)
      box(-700, 775, 2300, 500, 0, 0x719B8C)
      oval(57, 792, 751, 76, 0x397062)
      box(230, 127, 350, 102, 23, ink)
      box(248, 145, 314, 45, 14, 0x5F8275)
      for i in 0..<9 { oval(254 + Double(i) * 33, 160, 31, 22, 0x673824) }
      box(125, 194, 560, 612, 52, ink)
      box(153, 194, 532, 610, 44, paper)
      box(177, 219, 484, 226, 24, orange)
      box(211, 255, 240, 105, 14, ink)
      box(233, 278, 124, 10, 5, mint)
      box(233, 303, 187, 10, 5, mint)
      box(233, 328, 74, 10, 5, mint)
      oval(506, 247, 123, 123, ink)
      oval(518, 258, 100, 100, paper)
      box(563, 260, 10, 33, 4, ink)
      for x in [245.0, 288, 331, 374] { oval(x, 390, 17, 17, paper) }
      box(204, 469, 425, 275, 15, ink)
      box(239, 469, 390, 262, 10, 0x24564C)
      box(334, 451, 163, 87, 14, 0x7CA89B)
      box(353, 535, 25, 45, 5, ink)
      box(450, 535, 25, 45, 5, ink)
      box(361, 567, 8, 71, 4, 0xBD6838)
      box(459, 567, 8, 71, 4, 0xBD6838)
      oval(450, 626, 95, 85, paper)
      oval(469, 642, 57, 51, 0x24564C)
      box(315, 620, 182, 111, 30, paper)
      box(315, 620, 182, 30, 3, paper)
      box(315, 660, 182, 13, 0, orange)
      box(211, 730, 415, 20, 8, mint)
      if wide {
        for x in [-400.0, 910] {
          box(x, 463, 211, 340, 22, ink)
          box(x + 13, 491, 185, 7, 2, mint)
          oval(x + 39, 541, 133, 133, orange)
          oval(x + 72, 572, 67, 68, paper)
          box(x + 36, 715, 145, 9, 4, mint)
          box(x + 62, 744, 93, 9, 4, mint)
        }
      }
      let image = try #require(ctx.makeImage())
      let bytes = NSMutableData()
      let dest = try #require(
        CGImageDestinationCreateWithData(bytes, "public.png" as CFString, 1, nil))
      CGImageDestinationAddImage(dest, image, nil)
      try #require(CGImageDestinationFinalize(dest))
      return bytes as Data
    }
    @Test func recommendation() throws {
      let assets: A.Assets = [
        "machine": .init(try illustration(wide: false), alt: "Bean-to-cup machine"),
        "bar": .init(try illustration(wide: true), alt: "Machine and coffee bags"),
      ]
      let rows = [
        ["Three years", "Pods", "Bean-to-cup", "Premium"],
        ["Equipment", "$480", "$1,750", "$2,750"], ["Coffee", "$10,800", "$5,220", "$4,860"],
        ["Service", "$480", "$1,050", "$1,500"], ["Total", "$11,760", "$8,020", "$9,110"],
      ]
      let report = A.Document(
        [
          .heading("An office coffee machine for 24 cups a day"),
          .paragraph(
            "Approve up to $1,750 for a standard bean-to-cup machine, subject to a two-week trial. At our assumed volume, it costs $3,740 less than pods over three years and pays back the extra purchase price in about nine months."
          ),
          .image("bar"), .heading("Why the standard model wins", level: 2),
          .paragraph(
            "The grinder and brewer cost $1,270 more up front than the pod machine. Lower coffee costs save $1,860 each year. After an extra $190 for service, the office keeps $1,670 a year."
          ),
          .paragraph(
            "The premium model saves another two cents per cup. That amounts to $360 over three years, less than its $1,000 equipment premium and $450 in extra service."
          ),
          .pageBreak, .heading("What the office would spend"),
          .paragraph(
            "The model assumes 24 cups per workday, 250 workdays a year and three years of use. That gives us 18,000 cups. Coffee costs per serving are $0.60 for pods, $0.29 for whole beans and $0.27 for the premium machine."
          ),
          .table(rows), .heading("When pods make sense", level: 2),
          .paragraph(
            "At fewer than eight cups a day, pods cost less. The standard machine also loses its advantage if extra cleaning labor and downtime together exceed $1,670 per year at the planned volume."
          ),
          .heading("Before placing the order", level: 2),
          .list(
            [
              "Facilities should confirm counter space, power, water access and a daily cleaning owner.",
              "Run a two-week trial. Count cups and record cleaning minutes, service interruptions and queues.",
              "Request a written quote covering the grinder, water filters, service response time and replacement equipment.",
            ], ordered: true),
          .paragraph(
            "These are illustrative USD estimates. Taxes, milk, energy, staff time and financing are excluded. Replace the assumptions with supplier quotes before purchase."
          ),
        ], header: "FACILITIES   /   OFFICE PURCHASING",
        footer: "Coffee service     •     Illustrative estimates in USD     /", pageNumbers: true)
      let options: [(String, Double, Double, Double)] = [
        ("Pods", 480, 0.60, 160), ("Bean-to-cup", 1750, 0.29, 350), ("Premium", 2750, 0.27, 500),
      ]
      var grid: [[A.Cell]] = [
        [
          "Machine", "Purchase", "Per cup", "Service / yr", "Cups / day", "Days / yr", "Years",
          "Total cost",
        ].map { .text($0) }
      ]
      for (i, option) in options.enumerated() {
        let (name, price, rate, service) = option
        let r = i + 2
        let total = price + 3 * (rate * 6000 + service)
        grid.append([
          .text(name), .number(price, format: .currency), .number(rate, format: .currency),
          .number(service, format: .currency), .number(24), .number(250), .number(3),
          .formula(
            "B\(r)+(C\(r)*E\(r)*F\(r)+D\(r))*G\(r)", cached: total.rounded(), format: .currency),
        ])
      }
      let workbook = A.Workbook([
        .init(
          "Comparison", rows: grid, widths: [21, 16, 14, 18, 15, 14, 11, 18], rowHeight: 26,
          frozenHeader: true, table: true,
          chart: .init("Three-year ownership cost (USD)", values: 8)),
        .init(
          "Assumptions",
          rows: [
            [.text("Input"), .text("How to use this model")],
            [.text("Volume"), .text("Update cups, days and years across all three options.")],
            [.text("Unit costs"), .text("Replace illustrative USD values with supplier quotes.")],
            [.text("Scope"), .text("Excludes tax, labor, milk, energy and financing.")],
          ], widths: [24, 68], frozenHeader: true),
      ])
      let slides: [A.Slide] = [
        .init(
          "Coffee for the office", layout: .title,
          body: "A three-year purchasing decision\n24 cups per workday",
          image: .init("machine", fit: .cover), notes: "All prices are illustrative USD estimates."),
        .init(
          "Choose the standard bean-to-cup machine", layout: .textImage,
          body:
            "A $1,750 purchase cuts three-year costs by $3,740 versus pods.\n\nThe extra investment pays back in just over nine months.",
          image: .init("machine", fit: .contain),
          notes: "Confirm the service terms and daily cleaning owner."),
        .init(
          "Pods or whole beans?", layout: .comparison,
          rows: [
            ["Criterion", "Pods", "Bean-to-cup"], ["Purchase", "$480", "$1,750"],
            ["Coffee / cup", "$0.60", "$0.29"], ["Service / year", "$160", "$350"],
          ], image: .init("machine", fit: .cover)),
        .init(
          "Where the money goes", layout: .table, rows: rows,
          notes: "The cost model assumes 18,000 servings over three years."),
        .init(
          "The standard model costs the least",
          plot: .init(
            "Three-year cost in USD", labels: options.map { $0.0 }, values: [11760, 8020, 9110])),
        .init(
          "Two reasons to reconsider", layout: .twoColumns,
          body: "Low demand\n\nBelow eight cups per workday, pods cost less over three years.",
          second:
            "Hidden labor\n\nCleaning and downtime could absorb the $1,670 annual savings. Measure both during the trial."
        ),
        .init(
          "Run a two-week trial", layout: .closing,
          body:
            "Count servings, time the cleaning routine and confirm service coverage before committing $1,750.",
          notes: "Ask Facilities to collect a written quote and report back."),
      ]
      let deck = A.Presentation(slides)
      var files: [String: Data] = [:]
      for (name, request) in [
        ("Recommendation.docx", A.Request(.docx, .document(report))),
        ("Recommendation.pdf", .init(.pdf, .document(report))),
        ("Costs.xlsx", .init(.xlsx, .workbook(workbook))),
        ("Decision.pptx", .init(.pptx, .presentation(deck))),
        ("Decision.pdf", .init(.pdf, .presentation(deck))),
        ("Decision.keyx", .init(.keyx, .presentation(deck))),
      ] {
        let file = try A.create(json: JSONEncoder().encode(request), assets: assets)
        #expect(!file.isEmpty)
        files[name] = file
      }
      // Review an actual edit to the exported package. The added quote moves
      // a formula row and expands the table and chart. A new column shifts
      // the original amount references without changing their meaning.
      let costs = try #require(files["Costs.xlsx"])
      let expanded = try A.apply(.grid(sheet: "Comparison", change: .insertRow(4, [
        .text("Compact"), .number(1450), .number(0.34), .number(275),
        .number(24), .number(250), .number(3), .number(0)
      ])), to: costs)
      let calculated = try A.editFormulas([
        .init(sheet: "Comparison", cell: "H4", expected: .number(0),
              value: .formula("B4+(C4*E4*F4+D4)*G4"))
      ], in: expanded)
      let revised = try A.apply(.grid(sheet: "Comparison", change: .insertColumn(2, [
        .text("Quote"), .text("A"), .text("B"), .text("C"), .text("D")
      ])), to: calculated)
      let totals = try A.formulaTargets(in: revised).filter { $0.cell.hasPrefix("I") }
      #expect(totals.compactMap(\.cached).map { $0.rounded() } == [11760, 8020, 8395, 9110])
      files["Costs-Revised.xlsx"] = revised
      let original = try #require(files["Recommendation.pdf"])
      files["Reviewed.pdf"] = try A.apply(
        .pdf(
          .note(
            page: 1, text: "Confirm service coverage and obtain a written quote before ordering.")),
        to: original)
      let brief = """
        # Office coffee service

        Approve a two-week trial of a **standard bean-to-cup machine** before spending up to $1,750.
        At 24 cups per workday, the estimated three-year cost is $8,020, saving $3,740 over pods.

        ## Conditions for approval

        - Confirm the worktop, water and electrical requirements.
        - Track daily cleaning time, queues and interruptions.
        - Obtain a written service quote before placing the order.

        Illustrative USD estimates for 250 workdays per year.
        """
      for type in [A.Format.md, .txt, .rtf, .html, .xml] {
        files["Brief." + type.rawValue] = try A.create(.init(type, .markdown(brief)))
      }
      let table = ([rows[0], Array(repeating: "---", count: 4)] + rows.dropFirst()).map {
        "| " + $0.joined(separator: " | ") + " |"
      }.joined(separator: "\n")
      for type in [A.Format.csv, .tsv] {
        let original = try A.create(.init(type, .markdown(table)))
        files["Comparison." + type.rawValue] = try A.apply(
          .text(
            format: type, change: .cell(row: 5, column: 1, expected: "Total", value: "Total (USD)")),
          to: original)
      }
      let pdfBytes = try #require(files["Decision.pdf"])
      let pdf = try #require(PDFDocument(data: pdfBytes))
      let runs = try PowerPointTextEditor().textRuns(in: try #require(files["Decision.pptx"]))
      try #require(pdf.pageCount == slides.count)
      for (index, slide) in slides.enumerated() {
        let page = try #require(pdf.page(at: index))
        let size = page.bounds(for: .cropBox).size
        #expect(abs(size.width / size.height - 16.0 / 9) < 0.01)
        let text = try #require(page.string)
        let title = slide.title.filter { !$0.isWhitespace }
        #expect(text.filter { !$0.isWhitespace }.contains(title))
        let editable = runs.filter { $0.slideNumber == index + 1 }.map(\.text).joined()
        #expect(editable.filter { !$0.isWhitespace }.contains(title))
      }
      let payload = try JSONEncoder().encode(A.Request(.pptx, .presentation(deck)))
      files["Decision.json"] = try A.create(
        .init(.json, .source(String(decoding: payload, as: UTF8.self))))
      for (name, asset) in assets { files[name + ".png"] = asset.data }
      if let path = ProcessInfo.processInfo.environment["PICODOCS_SAMPLE_DIRECTORY"] {
        for (name, bytes) in files {
          try bytes.write(
            to: URL(fileURLWithPath: path).appendingPathComponent(name), options: .atomic)
        }
      }
    }
  }
#endif
