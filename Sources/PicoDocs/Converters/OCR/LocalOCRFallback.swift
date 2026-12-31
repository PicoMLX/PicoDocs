#if canImport(Vision)
  import CoreGraphics
  import Foundation

  /// A fresh Vision request (including its CPU retry) is always tried first.
  /// The host supplies an offline service with its own model lifetime and permissions.
  public struct LocalOCRFallback: OCRService {
    private let attempt: @Sendable (CGImage, [String]?, Bool) async throws -> OCRResult
    private let fallback: any OCRService
    private let defaults: [String]?

    public init(recognitionLanguages: [String]? = nil, fallback: any OCRService) {
      let vision = VisionOCRService()
      self.init(fallback: fallback, defaults: recognitionLanguages) { image, options, cpu in
        try await OCRResult(text: vision.recognizeOnce(in: image, languages: options, useCPU: cpu))
      }
    }

    init(
      fallback: any OCRService, defaults: [String]? = nil,
      attempt: @escaping @Sendable (CGImage, [String]?, Bool) async throws -> OCRResult
    ) {
      self.attempt = attempt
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
        return try await VisionOCRService.recovering { cpu in
          let result = try await attempt(image, options, cpu)
          return OCRResult(text: result.text, markdown: result.markdown, source: .vision)
        } local: { original in
          guard image.width <= 4000, image.height <= 4000 else { throw original }
          do {
            try Task.checkCancellation()
            let result = try await fallback.recognize(in: image, languages: options)
            try Task.checkCancellation()
            guard result.text.utf8.count <= 4_000_000,
              (result.markdown?.utf8.count ?? 0) <= 4_000_000
            else {
              throw original
            }
            return OCRResult(text: result.text, markdown: result.markdown, source: .localFallback)
          } catch {
            try Task.checkCancellation()
            if VisionOCRService.isCancellation(error) { throw CancellationError() }
            throw original
          }
        }
      } catch {
        if VisionOCRService.isCancellation(error) { throw CancellationError() }
        throw error
      }
    }
  }
#endif
