import Foundation
import ZIPFoundation

/// A bounded package transaction. Only modified XML parts are serialized again.
struct AuthoringParts {
  typealias Failure = Authoring.Failure
  var files: [String: Data] = [:]
  static let limit = 128 * 1024 * 1024
  init(_ data: Data) throws {
    guard data.count <= Self.limit else { throw Failure.limit("Package exceeds 128 MiB") }
    let count = try OOXMLPackageEditor.entryCount(
      in: data, unsupported: Failure.unsupported("Use a single-volume ZIP32 file"))
    guard count <= 8192 else { throw Failure.limit("Too many ZIP entries") }
    let zip = try Archive(data: data, accessMode: .read, pathEncoding: nil)
    var remaining = Self.limit
    var names = Set<String>()
    for entry in zip {
      try Task.checkCancellation()
      let name = entry.path
      guard names.insert(name.lowercased()).inserted, names.count <= count, !name.hasPrefix("/"),
        !name.contains("\\"), !name.split(separator: "/").contains(".."), entry.type != .symlink
      else { throw PicoDocsError.fileCorrupted }
      guard !name.lowercased().hasPrefix("_xmlsignatures/") else {
        throw Failure.unsupported("Signed package")
      }
      if entry.type == .directory && entry.uncompressedSize == 0 { continue }
      guard entry.type == .file, entry.uncompressedSize <= UInt64(remaining),
        let bytes = try ZIPEntryReader.read(zip, entry: entry, maxBytes: remaining),
        bytes.count == entry.uncompressedSize, bytes.crc32(checksum: 0) == entry.checksum
      else { throw PicoDocsError.fileCorrupted }
      files[name] = bytes
      remaining -= bytes.count
    }
    guard count == names.count else { throw PicoDocsError.fileCorrupted }
  }
  func data() throws -> Data {
    var out = try OOXMLPackageWriter()
    var remaining = Self.limit
    var names = Set<String>()
    for (key, value) in files {
      guard names.insert(key.lowercased()).inserted, value.count <= remaining else {
        throw Failure.limit("Package collision or size limit")
      }
      remaining -= value.count
      try out.addData(key, value)
    }
    return try out.data()
  }
  private func xmlLimit(_ path: String) -> Int {
    path == WordEditor.documentPath ? WordEditor.maximumDocumentBytes : PartXML.defaultLimit
  }
  func xml(_ path: String) throws -> PartXML {
    guard let bytes = files[path] else {
      throw Failure.unsupported("Missing part \(path.prefix(128))")
    }
    return try PartXML(bytes, maximumBytes: xmlLimit(path))
  }
  mutating func patch(_ path: String, _ edits: [OOXMLSourceXML.Splice]) throws {
    guard let data = files[path] else { throw PicoDocsError.fileCorrupted }
    let output = try OOXMLSourceXML.applying(edits, to: Array(data), maximumBytes: xmlLimit(path))
    _ = try PartXML(output, maximumBytes: xmlLimit(path))
    files[path] = output
  }
  mutating func append(_ path: String, _ xml: String, to tag: String) throws {
    let parent = try self.xml(path).one(tag)
    guard !parent.selfClosing else { throw Failure.unsupported("Empty \(tag)") }
    let end = parent.body.upperBound
    try patch(path, [.init(range: end..<end, replacement: xml)])
  }
}

struct PartXML {
  typealias Element = OOXMLSourceXML.Element
  let bytes: [UInt8]
  let elements: [Element]
  static let defaultLimit = 16 * 1024 * 1024
  init(_ data: Data, maximumBytes: Int = Self.defaultLimit, textElements: Set<String> = ["t", "v"])
    throws
  {
    guard data.count <= maximumBytes else {
      throw Authoring.Failure.limit("XML exceeds \(maximumBytes) bytes")
    }
    bytes = Array(data)
    var found: [Element] = []
    try OOXMLSourceXML.scan(
      data, unsupported: Authoring.Failure.unsupported("Expected UTF-8 XML"),
      textElements: textElements
    ) { e, _, end in
      if end {
        guard found.count < 150000 else { throw Authoring.Failure.limit("Too many XML elements") }
        found.append(e)
      }
    }
    elements = found
  }
  func all(_ tag: String, in parent: Element? = nil) -> [Element] {
    elements.filter { e in
      e.qualifiedName == tag && (parent.map { $0.body.contains(e.opening.lowerBound) } ?? true)
    }
  }
  func one(_ tag: String, in parent: Element? = nil) throws -> Element {
    let matches = all(tag, in: parent)
    guard matches.count == 1, let item = matches.first else {
      throw Authoring.Failure.unsupported("Expected one \(tag)")
    }
    return item
  }
  func string(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
  func attribute(_ attribute: String, _ value: String, on e: Element) throws
    -> OOXMLSourceXML.Splice
  {
    guard let range = OOXMLSourceXML.attribute(attribute, on: e, in: bytes) else {
      throw Authoring.Failure.unsupported("Missing \(attribute)")
    }
    return .init(range: range, replacement: OOXMLPackageWriter.escapeAttribute(value))
  }
}
