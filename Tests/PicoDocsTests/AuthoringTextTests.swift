import Foundation
import Testing

@testable import PicoDocs

struct AuthoringTextTests {
  typealias A = Authoring
  @Test(arguments: [A.Format.txt, .md, .html, .xml, .json])
  func utf8Source(_ format: A.Format) throws {
    let content = format == .json ? #"{"name":"Anna"}"# : "<name>Anna</name>\r\n"
    let bytes = try A.create(json: JSONEncoder().encode(A.Request(format, .source(content))))
    let original = Data([0xef, 0xbb, 0xbf]) + bytes
    let edit = A.Edit.text(format: format, change: .replace(find: "Anna", with: "Zoë 東京 🍎"))
    let changed = try A.apply(
      JSONDecoder().decode(A.Edit.self, from: JSONEncoder().encode(edit)), to: original)
    #expect(
      changed == Data([0xef, 0xbb, 0xbf])
        + Data(content.replacingOccurrences(of: "Anna", with: "Zoë 東京 🍎").utf8))
    #expect(throws: (any Error).self) { try A.apply(edit, to: changed) }
  }

  @Test func sourceValidation() throws {
    for (format, value) in [
      (A.Format.json, "{"), (.xml, "<x>"), (.xml, "<!DOCTYPE x SYSTEM \"file:///tmp/file\"><x/>"),
      (.csv, "a,b\nc"), (.csv, "a,\"bad"), (.tsv, "a\t =SUM(1)"), (.docx, "raw"),
    ] {
      #expect(throws: (any Error).self) { try A.create(.init(format, .source(value))) }
    }
    #expect(throws: (any Error).self) {
      try A.apply(
        .text(format: .txt, change: .replace(find: "aa", with: "xy")), to: Data("aaa".utf8))
    }
    #expect(throws: (any Error).self) {
      try A.apply(.text(format: .json, change: .append("}")), to: Data("{}".utf8))
    }
    #expect(throws: (any Error).self) {
      try A.apply(.text(format: .md, change: .append("hello")), to: Data([255]))
    }
    #expect(throws: (any Error).self) {
      try A.create(.init(.html, .markdown("![alt](https://example.org/img.jpg)")))
    }
  }

  @Test func delimitedCellPatch() throws {
    let input = "\"Product\",Price\r\n\"First\r\n\"\"item\"\"\",-2\r\n"
    let file = try A.create(.init(.csv, .source(input)))
    let updated = try A.apply(
      .text(
        format: .csv,
        change: .cell(row: 2, column: 1, expected: "First\r\n\"item\"", value: "新品, XL")), to: file)
    #expect(String(decoding: updated, as: UTF8.self) == "\"Product\",Price\r\n\"新品, XL\",-2\r\n")
    let extended = try A.apply(.text(format: .csv, change: .append("New,4")), to: updated)
    #expect(String(decoding: extended, as: UTF8.self).hasSuffix("\r\nNew,4"))
    #expect(throws: (any Error).self) {
      try A.apply(
        .text(format: .csv, change: .cell(row: 2, column: 2, expected: "-2", value: "=BAD()")),
        to: file)
    }
    #expect(throws: (any Error).self) {
      try A.apply(
        .text(format: .csv, change: .cell(row: Int.min, column: 0, expected: "", value: "x")),
        to: file)
    }
  }

  @Test(arguments: [A.Format.txt, .md, .html, .xml, .csv, .tsv])
  func markdown(_ format: A.Format) throws {
    let result = try A.create(
      .init(format, .markdown("| **Item** | Cost |\n| --- | --- |\n| Beans | 4 |")))
    #expect(String(decoding: result, as: UTF8.self).contains("Beans"))
    if format == .tsv || format == .csv {
      let edit = A.Edit.text(
        format: format, change: .cell(row: 2, column: 2, expected: "4", value: "5"))
      #expect(try A.apply(edit, to: result) != result)
    }
  }

  @Test func simpleRTF() async throws {
    let input = Data(#"{\rtf1\ansi{\fonttbl\f0 Helvetica;}\pard\b Coffee\b0  plan}"#.utf8)
    let edit = A.Edit.text(format: .rtf, change: .replace(find: "Coffee", with: "Café"))
    let output = try A.apply(edit, to: input)
    let more = try A.apply(.text(format: .rtf, change: .append("Next {step}")), to: output)
    let parsed = try await PicoDocsEngine.convert(data: more, filename: "a.rtf").markdown()
    #expect(parsed.contains("Café"))
    #expect(parsed.contains("Next"))
    #expect(throws: (any Error).self) {
      try A.apply(edit, to: Data(#"{\rtf1\pard Coffee{\object x}}"#.utf8))
    }
    if ExportableFileType.rtf.isImplemented {
      let file = try A.create(.init(.rtf, .markdown("Coffee plan")))
      let edited = try A.apply(edit, to: file)
      #expect(
        try await PicoDocsEngine.convert(data: edited, filename: "a.rtf").markdown().contains(
          "Café"))
    }
  }
}

extension AuthoringTextTests {
  @Test func unicodeFallbackScope() throws {
    let op = A.Edit.text(format: .rtf, change: .replace(find: "b", with: "X"))
    for source in [
      #"{\rtf1\ansi\pard\uc2\u945ab tail}"#,
      #"{\rtf1\ansi\pard\uc2\u945\'61b tail}"#,
      #"{\rtf1\ansi\pard\uc2{\uc0}\u945ab tail}"#,
    ] {
      #expect(throws: (any Error).self) { try A.apply(op, to: Data(source.utf8)) }
    }
    for source in [
      #"{\rtf1\ansi\pard\uc0\u945b}"#,
      #"{\rtf1\ansi\pard\uc1\u945\'61b}"#,
      #"{\rtf1\ansi\pard\uc0{\uc2}\u945b}"#,
    ] {
      let edited = try A.apply(op, to: Data(source.utf8))
      #expect(String(decoding: edited, as: UTF8.self).contains(#"{\uc1 X}"#))
    }
  }
}
