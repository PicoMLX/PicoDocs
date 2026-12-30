import Foundation

/// Creation only. Input packages are fixed resources, never supplied by the
/// model. The editors continue to use the stricter source-preserving paths.
struct NativeWriter {
  typealias Wire = IWAEditWire
  typealias Bytes = [UInt8]
  typealias Failure = Authoring.Failure
  static let document = "Index/Document.iwa"
  static let metadata = "Index/Metadata.iwa"
  static let invalid = Failure.unsupported("Missing or incompatible native starter")
  var parts: AuthoringParts

  init(_ resource: String) throws {
    guard
      let url = Bundle.module.url(
        forResource: resource, withExtension: "iwaseed", subdirectory: "NativeResources")
    else {
      throw Self.invalid
    }
    parts = try AuthoringParts(Data(contentsOf: url))
    let path = "Metadata/Properties.plist"
    guard let data = parts.files[path],
      var properties = try PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any]
    else { throw Self.invalid }
    let id = UUID().uuidString
    let version = UUID().uuidString
    for key in ["documentUUID", "shareUUID", "stableDocumentUUID"] { properties[key] = id }
    properties["privateUUID"] = UUID().uuidString
    properties["versionUUID"] = version
    properties["revision"] = "0::" + version
    parts.files[path] = try PropertyListSerialization.data(
      fromPropertyList: properties, format: .binary, options: 0)
    parts.files["Metadata/DocumentIdentifier"] = Data(id.utf8)
    for key in parts.files.keys where key.hasPrefix("preview") { parts.files[key] = nil }
    try update(Self.metadata, type: 11006) { bytes in
      try Self.setting(bytes, [2: Self.field(2, Self.field(2, Array(version.utf8)) + Self.scalar(3, 0))])
    }
  }

  func stream(_ path: String) throws -> Bytes {
    guard let data = parts.files[path] else { throw Self.invalid }
    return try Snappy.decompressIWA(
      Array(data), maximumOutputBytes: IWAEditingPackage.maximumStreamBytes)
  }

  static func scalar(_ n: Int, _ value: Int) -> Bytes { Wire.varint(n * 8) + Wire.varint(value) }
  static func field(_ n: Int, _ value: Bytes) -> Bytes {
    Wire.varint(n * 8 + 2) + Wire.varint(value.count) + value
  }
  static func ref(_ n: Int, _ id: Int) -> Bytes { field(n, scalar(1, id)) }

  /// Keep the byte representation of every other protobuf field. Replacements
  /// include their tags and may contain several occurrences of a repeated field.
  static func setting(_ bytes: Bytes, _ fields: [Int: Bytes]) throws -> Bytes {
    let parsed = try Wire.fields(in: bytes, range: bytes.indices)
    var remaining = fields
    var start = 0
    var out: Bytes = []
    for f in parsed {
      let end = f.value.upperBound
      if fields[f.number] != nil {
        if let replacement = remaining.removeValue(forKey: f.number) { out += replacement }
      } else {
        out += bytes[start..<end]
      }
      start = end
    }
    for key in remaining.keys.sorted() { out += remaining[key] ?? [] }
    return out
  }

  static func values(_ n: Int, in bytes: Bytes) throws -> [Bytes] {
    try Wire.fields(in: bytes, range: bytes.indices).filter { $0.number == n }.map {
      Array(bytes[$0.value])
    }
  }

  /// Rebuild one single-message archive record including its message length,
  /// packed object references and the length of the enclosing archive header.
  static func record(_ obj: Wire.Object, in bytes: Bytes, payload: Bytes, references: [Int]? = nil)
    throws -> Bytes
  {
    guard let envelope = obj.envelope else { throw Self.invalid }
    let begin = envelope.headerPrefix.upperBound
    let header = Array(bytes[begin..<begin + envelope.headerSize])
    var updates = [3: scalar(3, payload.count)]
    if let references { updates[5] = field(5, references.flatMap(Wire.varint)) }
    let info = try setting(Array(bytes[envelope.messageInfo.value]), updates)
    let revised = try setting(header, [2: field(2, info)])
    return Wire.varint(revised.count) + revised + payload
  }

  mutating func update(
    _ path: String, type: UInt64, id: UInt64? = nil, references: [Int]? = nil,
    _ body: (Bytes) throws -> Bytes
  ) throws {
    let bytes = try stream(path)
    let objects = try Wire.objects(in: bytes).filter {
      $0.type == type && (id == nil || $0.identifier == id)
    }
    guard objects.count == 1, let obj = objects.first, let envelope = obj.envelope else {
      throw Self.invalid
    }
    let payload = try body(Array(bytes[obj.payload]))
    let record = try Self.record(obj, in: bytes, payload: payload, references: references)
    let range = envelope.headerPrefix.lowerBound..<obj.payload.upperBound
    let stream = try Wire.applying(
      [.init(range: range, bytes: record)], to: bytes, in: bytes.indices,
      maximumBytes: IWAEditingPackage.maximumStreamBytes)
    parts.files[path] = try IWAEditingPackage.framed(stream)
  }
}
