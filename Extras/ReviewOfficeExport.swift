// Developer-only macOS proof sheets. Input is a PDF exported by the app
// under review. Optionally pass the matching PicoDocs presentation request.
import AppKit
import PDFKit

func require(_ condition: Bool, _ message: String) {
  guard condition else {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
  }
}

struct Request: Decodable {
  struct Deck: Decodable {
    struct Slide: Decodable { let title: String }
    let slides: [Slide]
  }
  let presentation: Deck
}

func normalized(_ text: String) -> String {
  text.lowercased().filter { $0.isLetter || $0.isNumber }
}

let args = CommandLine.arguments
require(
  (3...4).contains(args.count),
  "Usage: swift Extras/ReviewOfficeExport.swift export.pdf proof.png [slides.json]")
let destination = URL(fileURLWithPath: args[2])
require(destination.pathExtension.lowercased() == "png", "Choose a PNG output")
let titles =
  try args.count == 4
  ? JSONDecoder().decode(Request.self, from: Data(contentsOf: URL(fileURLWithPath: args[3])))
    .presentation.slides.map(\.title) : nil
guard let pdf = PDFDocument(url: URL(fileURLWithPath: args[1])) else { exit(1) }
require(!pdf.isLocked && (1...32).contains(pdf.pageCount), "Use an unlocked PDF with 1–32 pages")
require(titles == nil || titles?.count == pdf.pageCount, "Expected one PDF page per slide")
let width = 520
let height = titles == nil ? 660 : 296
let columns = min(2, pdf.pageCount)
let rows = (pdf.pageCount + columns - 1) / columns
let size = NSSize(width: columns * width, height: rows * height)
let image = NSImage(size: size)
image.lockFocus()
NSColor(calibratedWhite: 0.85, alpha: 1).setFill()
NSRect(origin: .zero, size: size).fill()
for i in 0..<pdf.pageCount {
  guard let page = pdf.page(at: i) else { exit(1) }
  let text = page.string ?? ""
  let box = page.bounds(for: .cropBox)
  let label = "Page \(i+1)"
  require(box.width > 0 && box.height > 0, label + " has empty bounds")
  require(!normalized(text).isEmpty, label + " has no searchable text")
  if let titles {
    require(abs(box.width / box.height - 16.0 / 9) < 0.01, label + " is not widescreen")
    require(normalized(text).contains(normalized(titles[i])), label + " is missing " + titles[i])
  }
  let scale = min(CGFloat(width - 12) / box.width, CGFloat(height - 12) / box.height)
  let target = NSSize(width: box.width * scale, height: box.height * scale)
  let center = NSPoint(
    x: i % columns * width + width / 2, y: (rows - 1 - i / columns) * height + height / 2)
  let rect = NSRect(
    x: center.x - target.width / 2, y: center.y - target.height / 2,
    width: target.width, height: target.height)
  NSColor.white.setFill()
  rect.fill()
  page.thumbnail(of: target, for: .cropBox).draw(in: rect)
  print(
    label, Int(box.width), Int(box.height),
    text.prefix(65).replacingOccurrences(of: "\n", with: " "))
}
image.unlockFocus()
guard let data = image.tiffRepresentation,
  let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
else { exit(1) }
try png.write(to: destination, options: .withoutOverwriting)
