import Foundation

extension Authoring {
  /// A transaction on one caller-owned revision. Positions refer to the result of the preceding step.
  public struct EditPlan: Codable, Sendable {
    public let format: Format
    public let steps: [Edit]
    public static let version = 1
    public static let maximumSteps = 16

    public init(format: Format, steps: [Edit]) throws {
      guard (1...Self.maximumSteps).contains(steps.count) else {
        throw Failure.invalid("Supply 1–16 steps")
      }
      for step in steps {
        switch (format, step) {
        case (.docx, .docx), (.pptx, .pptx), (.xlsx, .grid), (.xlsx, .formulas), (.pdf, .pdf): break
        case (.xlsx, .office(let target, _)) where target.format == .xlsx: break
        case (_, .text(let kind, _)) where kind == format && Self.textFormats.contains(kind): break
        default: throw Failure.invalid("Use only supported \(format.rawValue) operations")
        }
      }
      self.format = format
      self.steps = steps
    }

    public static let textFormats: [Format] = [.txt, .md, .csv, .tsv, .json, .xml, .html]

    private enum Field: String, CodingKey { case version, format, steps }
    private struct Key: CodingKey {
      let stringValue: String
      var intValue: Int? { nil }
      init(stringValue: String) { self.stringValue = stringValue }
      init?(intValue: Int) { return nil }
    }
    public init(from decoder: Decoder) throws {
      let fields = try decoder.container(keyedBy: Field.self)
      guard try fields.decode(Int.self, forKey: .version) == Self.version else {
        throw Failure.invalid("Use edit plan version 1")
      }
      let format = try fields.decode(Format.self, forKey: .format)
      var array = try fields.nestedUnkeyedContainer(forKey: .steps)
      var steps: [Edit] = []
      while !array.isAtEnd {
        guard steps.count < Self.maximumSteps else { throw Failure.limit("Use at most 16 steps") }
        let item = try array.superDecoder()
        guard try item.container(keyedBy: Key.self).allKeys.count == 1 else {
          throw Failure.invalid("Supply one operation per step")
        }
        switch format {
        case .docx: steps.append(.docx(try WordEdit(from: item)))
        case .pptx: steps.append(.pptx(try SlideEdit(from: item)))
        case .pdf: steps.append(.pdf(try PDFEdit(from: item)))
        case .xlsx: steps.append(try Edit(from: item))
        default: steps.append(.text(format: format, change: try TextChange(from: item)))
        }
      }
      try self.init(format: format, steps: steps)
    }

    public func encode(to encoder: Encoder) throws {
      var fields = encoder.container(keyedBy: Field.self)
      try fields.encode(Self.version, forKey: .version)
      try fields.encode(format, forKey: .format)
      var array = fields.nestedUnkeyedContainer(forKey: .steps)
      for step in steps {
        switch step {
        case .docx(let value): try array.encode(value)
        case .pptx(let value): try array.encode(value)
        case .pdf(let value): try array.encode(value)
        case .text(_, let value): try array.encode(value)
        default: try array.encode(step)
        }
      }
    }
  }

  public struct StepFailure: Error, Codable, Sendable, LocalizedError {
    public enum Code: String, Codable, Sendable { case invalid, unsupported, limit, stale }
    public let step: Int
    public let code: Code
    public let message: String
    public var errorDescription: String? { "Step \(step) (\(code.rawValue)) \(message)" }
    init(_ index: Int, _ error: Error) {
      step = index
      switch error {
      case Failure.invalid(let reason):
        code = .invalid
        message = reason
      case Failure.limit(let reason):
        code = .limit
        message = reason
      case Failure.stale(let reason):
        code = .stale
        message = reason
      case Failure.unsupported(let reason):
        code = .unsupported
        message = reason
      case PicoDocsError.editTextNotFound, PicoDocsError.editTextAmbiguous:
        code = .stale
        message = "Refresh the document and quote a unique phrase"
      case PicoDocsError.editEmptyFind:
        code = .invalid
        message = "Supply nonempty search text"
      case PowerPointTextEditor.EditError.staleRun:
        code = .stale
        message = "Inspect the slide again and quote a unique phrase"
      default:
        code = .unsupported
        message = "Check the file, target and operation before retrying"
      }
    }
  }

  /// Validation uses the same editors as execution. No caller bytes are changed.
  public static func execute(_ plan: EditPlan, on data: Data, format: Format, assets: Assets = [:])
    throws -> Data
  {
    guard format == plan.format else {
      throw Failure.invalid("Match the plan to the file extension")
    }
    guard try JSONEncoder().encode(plan).count <= 1_000_000 else {
      throw Failure.limit("Use a plan up to 1 MB")
    }
    var remaining = 128 << 20
    var result = data
    for (index, edit) in plan.steps.enumerated() {
      try Task.checkCancellation()
      do {
        guard result.count <= min(32 << 20, remaining) else {
          throw Failure.limit("Reduce file size or split the plan")
        }
        remaining -= result.count
        result = try apply(edit, to: result, assets: assets)
        guard result.count <= 32 << 20 else { throw Failure.limit("Output exceeds 32 MiB") }
      } catch is CancellationError { throw CancellationError() } catch {
        throw StepFailure(index + 1, error)
      }
    }
    try Task.checkCancellation()
    return result
  }

  public static func execute(planJSON: Data, on data: Data, format: Format, assets: Assets = [:])
    throws -> Data
  {
    guard planJSON.count <= 1_000_000 else { throw Failure.limit("Use a plan up to 1 MB") }
    return try execute(
      decodeRequest(EditPlan.self, json: planJSON), on: data, format: format, assets: assets)
  }

  public static func validate(_ plan: EditPlan, on data: Data, format: Format, assets: Assets = [:])
    throws -> Int
  {
    try execute(plan, on: data, format: format, assets: assets).count
  }
}
