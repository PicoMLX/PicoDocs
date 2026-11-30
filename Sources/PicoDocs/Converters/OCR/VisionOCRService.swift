//
//  VisionOCRService.swift
//  PicoDocs
//
//  On-device OCR via Apple's Vision framework. System-provided, so there is no
//  model bundle or third-party dependency — recognition runs entirely on the
//  device. Shared by `PDFConverter` (fallback for image-only pages) and
//  `ImageOCRConverter` (standalone images). Apple-platform only: the whole file
//  is gated on `canImport(Vision)`.
//

#if canImport(Vision)
import Foundation
import CoreGraphics
import Vision

/// Recognizes text in a `CGImage` using Vision's `VNRecognizeTextRequest`.
///
/// The recognition call is synchronous and CPU-intensive
/// (Vision offers no async variant on the platforms PicoDocs
/// targets — the async `RecognizeTextRequest` is iOS 18 / macOS 15, past our
/// deployment floor), so this service uses `runOffCooperativePool` to keep the
/// blocking work off the Swift concurrency cooperative thread pool.
public struct VisionOCRService: OCRService {

    private let recognitionLanguages: [String]?

    /// Use the supplied languages in priority order. Pass nil for Vision's defaults.
    public init(recognitionLanguages: [String]? = nil) {
        self.recognitionLanguages = recognitionLanguages
    }

    /// Language identifiers supported by the service's accurate request on this device.
    public static func supportedRecognitionLanguages() throws -> [String] {
        try makeRequest(languages: nil).supportedRecognitionLanguages()
    }

    /// Discretizes Vision's normalized (0...1) y-coordinate into fixed rows so
    /// observations on the same visual line group together. Also the minimum y
    /// gap that counts as a new line.
    private static let rowHeight: CGFloat = 0.012

    /// Recognized text as lines in natural reading order (top-to-bottom, then
    /// left-to-right). Empty when the image holds no legible text.
    private func recognizeLines(in image: CGImage, languages: [String]?) throws -> [String] {
        let request = Self.makeRequest(languages: languages ?? recognitionLanguages)

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])

        let lines = (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { (candidate: $0, bounds: observation.boundingBox) }
        }
        let orientation = Self.rotation(for: lines.map(\.candidate), width: image.width, height: image.height)

        // Bucket the upright y coordinate before sorting. Fixed buckets keep
        // the row comparison transitive and group observations on one line.
        // This order is for single-column pages.
        let positioned: [(text: String, row: CGFloat, x: CGFloat)] = lines.map { line in
            let position = orientation.bottomLeft(of: line.bounds)
            let row = (position.y / Self.rowHeight).rounded(.down)
            return (line.candidate.string, row, position.x)
        }
        return positioned
            .sorted { lhs, rhs in lhs.row == rhs.row ? lhs.x < rhs.x : lhs.row > rhs.row }
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func makeRequest(languages: [String]?) -> VNRecognizeTextRequest {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if let languages { request.recognitionLanguages = languages }
        return request
    }

    private enum Rotation: Hashable {
        case upright, upsideDown, left, right

        func bottomLeft(of box: CGRect) -> CGPoint {
            switch self {
            case .upright: CGPoint(x: box.minX, y: box.minY)
            case .upsideDown: CGPoint(x: 1 - box.maxX, y: 1 - box.maxY)
            case .left: CGPoint(x: box.minY, y: 1 - box.maxX)
            case .right: CGPoint(x: 1 - box.maxY, y: box.minX)
            }
        }
    }

    /// Vision recognizes letters on rotated images but reports positions in
    /// the input coordinate system. Several agreeing Latin lines establish
    /// which axis and direction represent left-to-right text.
    private static func rotation(for candidates: [VNRecognizedText], width: Int, height: Int) -> Rotation {
        var votes: [Rotation: Int] = [:]
        var samples = 0
        for candidate in candidates.prefix(16) {
            let text = candidate.string
            let letters = text.indices.filter { text[$0].isLetter }
            let ascii = letters.filter { text[$0].isASCII }
            guard ascii.count >= 8, ascii.count * 4 >= letters.count * 3,
                  let first = ascii.first, let last = ascii.last,
                  let start = try? candidate.boundingBox(for: first..<text.index(after: first)),
                  let end = try? candidate.boundingBox(for: last..<text.index(after: last)) else { continue }

            let dx = (end.boundingBox.midX - start.boundingBox.midX) * CGFloat(width)
            let dy = (end.boundingBox.midY - start.boundingBox.midY) * CGFloat(height)
            let dominant = max(abs(dx), abs(dy))
            guard dominant >= 24, dominant >= 4 * min(abs(dx), abs(dy)) else { continue }
            let direction: Rotation
            if abs(dx) > abs(dy) {
                direction = dx > 0 ? .upright : .upsideDown
            } else {
                direction = dy > 0 ? .left : .right
            }
            votes[direction, default: 0] += 1
            samples += 1
        }
        guard let strongest = votes.max(by: { $0.value < $1.value }),
              strongest.value >= 3, strongest.value * 4 >= samples * 3 else { return .upright }
        return strongest.key
    }

    /// Recognized text as newline-separated lines. An explicit language list
    /// overrides the instance configuration for this request.
    public func recognizeText(in image: CGImage, languages: [String]?) async throws -> String {
        try Task.checkCancellation()
        let text = try await Self.runOffCooperativePool {
            try recognizeLines(in: image, languages: languages).joined(separator: "\n")
        }
        try Task.checkCancellation()
        return text
    }

    /// Runs synchronous image decoding, PDF rasterization or Vision recognition
    /// on a background dispatch queue, bridged back via a checked continuation.
    ///
    /// `VNImageRequestHandler.perform` is synchronous and can run for hundreds of
    /// ms to seconds. Calling it directly from an `async` converter would occupy
    /// a cooperative thread-pool thread for that whole duration; the pool is
    /// width-limited (~core count), so under concurrent/batch conversion that can
    /// starve unrelated tasks. Offloading keeps the pool responsive. The decode /
    /// rasterization belongs inside `work` too, so that heavy step is off-pool as
    /// well and only `Sendable` values cross the boundary.
    static func runOffCooperativePool<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }
}

/// Hands a non-`Sendable` value to a single background closure. Safe because the
/// value is transferred, not shared: it is read by exactly one
/// `runOffCooperativePool` closure and never touched concurrently. Used to pass a
/// `PDFPage` (PDFKit types aren't `Sendable`) into the off-pool OCR closure.
struct UnsafeSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
#endif
