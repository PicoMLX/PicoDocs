#if canImport(CoreGraphics)
import CoreGraphics

/// Recognizes text in an upright image supplied by an image or PDF converter.
/// Return an empty string when the image contains no legible text.
public protocol OCRService: Sendable {
    /// Converters pass `nil` to use the service's default languages.
    func recognizeText(in image: CGImage, languages: [String]?) async throws -> String
}
#endif
