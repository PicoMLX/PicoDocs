#if canImport(CoreGraphics)
import CoreGraphics

/// Recognized text and an optional Markdown representation of the same page.
public struct OCRResult: Sendable {
    public enum Source: String, Sendable {
        case vision = "vision-ocr"
        case localFallback = "local-fallback-ocr"
    }

    public let source: Source?
    public let text: String
    /// Use `nil` when the service supplies only text.
    public let markdown: String?

    public init(text: String, markdown: String? = nil) {
        self.init(text: text, markdown: markdown, source: nil)
    }

    init(text: String, markdown: String?, source: Source?) {
        self.source = source
        self.text = text
        self.markdown = markdown
    }
}

/// Recognizes text in an upright image supplied by an image or PDF converter.
/// Return an empty string when the image contains no legible text.
public protocol OCRService: Sendable {
    /// Converters pass `nil` to use the service's default languages.
    func recognizeText(in image: CGImage, languages: [String]?) async throws -> String

    /// Override when the service can provide Markdown for the page.
    func recognize(in image: CGImage, languages: [String]?) async throws -> OCRResult
}

public extension OCRService {
    func recognize(in image: CGImage, languages: [String]?) async throws -> OCRResult {
        OCRResult(text: try await recognizeText(in: image, languages: languages))
    }
}
#endif
