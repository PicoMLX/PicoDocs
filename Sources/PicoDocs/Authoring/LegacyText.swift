import Foundation

/// Re-encode only the lengths enclosing a single storage field. Callers
/// establish ownership and that all associated offsets are anchored at zero.
enum LegacyText {
  static func supported(_ text: String) -> Bool {
    !text.isEmpty && text.utf8.count <= 32768
      && !text.unicodeScalars.contains {
        CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
          || $0.value == 0xfffc
      }
  }
  static func rewrite(_ value: String, range: Range<Int>, in stream: [UInt8]) throws -> [UInt8] {
    guard supported(value) else {
      throw Authoring.Failure.invalid("Use a single plain line up to 32 KiB")
    }
    let records = try IWAEditWire.objects(in: stream).filter {
      $0.type == 2001 && $0.payload.contains(range.lowerBound)
    }
    guard records.count == 1, let object = records.first,
      let field = try IWAEditWire.fields(in: stream, range: object.payload).first(where: {
        $0.number == 3 && $0.value == range
      })
    else { throw PicoDocsError.fileCorrupted }
    let change = try IWAEditWire.replacing(field, with: Array(value.utf8))
    let limit = IWAEditingPackage.maximumStreamBytes
    let payload = try IWAEditWire.applying(
      [change], to: stream, in: object.payload, maximumBytes: limit)
    return try IWAEditWire.applying(
      IWAEditWire.replacing(object, with: payload), to: stream, in: stream.indices,
      maximumBytes: limit)
  }
}
