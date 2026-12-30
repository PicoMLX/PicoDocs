#if canImport(Vision)
import CoreGraphics
import Foundation

/// A fresh Vision request (including its CPU retry) is always tried first.
/// The host supplies an offline service with its own model lifetime and permissions.
public struct LocalOCRFallback: OCRService {
    private let primary: any OCRService
    private let fallback: any OCRService
    private let defaults: [String]?

    public init(recognitionLanguages: [String]? = nil, fallback: any OCRService) {
        self.init(primary: VisionOCRService(), fallback: fallback, defaults: recognitionLanguages)
    }

    init(primary: any OCRService, fallback: any OCRService, defaults: [String]? = nil) {
        self.primary = primary
        self.fallback = fallback
        self.defaults = defaults
    }

    public func recognizeText(in image: CGImage, languages: [String]?) async throws -> String {
        try await recognize(in: image, languages: languages).text
    }

    public func recognize(in image: CGImage, languages: [String]?) async throws -> OCRResult {
        try Task.checkCancellation()
        let options = languages ?? defaults
        do {
            let result = try await primary.recognize(in: image, languages: options)
            try Task.checkCancellation()
            return OCRResult(text: result.text, markdown: result.markdown, source: .vision)
        } catch {
            try Task.checkCancellation()
            if VisionOCRService.isCancellation(error) { throw CancellationError() }
            guard !(error is PicoDocsError), VisionOCRService.shouldRetry(error),
                  image.width <= 4000, image.height <= 4000 else { throw error }
            let original = error
            do {
                try Task.checkCancellation()
                let result = try await fallback.recognize(in: image, languages: options)
                try Task.checkCancellation()
                guard result.text.utf8.count <= 4_000_000, (result.markdown?.utf8.count ?? 0) <= 4_000_000 else {
                    throw original
                }
                return OCRResult(text: result.text, markdown: result.markdown, source: .localFallback)
            } catch {
                try Task.checkCancellation()
                if VisionOCRService.isCancellation(error) { throw CancellationError() }
                throw original
            }
        }
    }
}
#endif
