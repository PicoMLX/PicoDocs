//
//  ImageOCRConverter.swift
//  PicoDocs
//
//  Converts a standalone image (screenshot, scan, photo) by running on-device
//  Vision OCR over it, making the detector's existing `.image` classification
//  actually convertible. Registered only where Vision is available (see
//  `DocumentConverterRegistry.makeDefault`). Honors `StreamInfo.enableOCR`.
//

#if canImport(Vision)
import Foundation
import CoreGraphics
import ImageIO
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

public struct ImageOCRConverter: DocumentConverter {

    private let ocr: any OCRService

    public init() { self.init(ocr: VisionOCRService()) }

    /// Use another OCR service for raster images.
    public init(ocr: any OCRService) { self.ocr = ocr }

    public func accepts(_ info: StreamInfo) -> Bool {
        info.detectedFormat == .image
    }

    public func convert(_ data: Data, info: StreamInfo) async throws -> ConverterResult {
        // OCR is the only way to get text out of an image; if the caller disabled
        // it, decline so the input surfaces as unsupported (its pre-OCR behavior)
        // rather than as an empty success.
        guard info.enableOCR else { throw ConverterError.notAccepted }

        // Multi-page TIFFs (e.g. scanner output) pack several pages into one file.
        // Other image types — including animated GIF/PNG and multi-image HEIC —
        // are treated as a single image (frame 0) so an animation doesn't emit a
        // section per frame. (Reaching this converter means the detector matched
        // `info.utType` to `.image`, so the concrete type is known here.)
        let isMultiPage = info.utType?.conforms(to: .tiff) ?? false

        // Frame count. Only a multi-page container needs a peek; a single image is
        // always one frame, so the common path skips this extra hop.
        let frameCount: Int
        if isMultiPage {
            try Task.checkCancellation()
            frameCount = try await VisionOCRService.runOffCooperativePool { () throws -> Int in
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                    throw PicoDocsError.fileCorrupted
                }
                return max(CGImageSourceGetCount(source), 1)
            }
        } else {
            frameCount = 1
        }

        // Decode each frame off the cooperative pool before calling the service.
        // Check cancellation between frames. Skip a failed frame so other TIFF
        // pages survive. Surface the first error when all frames are empty.
        var frameTexts: [String] = []
        var structuredFrames = Set<Int>()
        var markdown = OCRMarkdown()
        var firstError: Error?
        var failures: [Int] = []
        var sources: [Int: String] = [:]
        for index in 0..<frameCount {
            try Task.checkCancellation()
            let result: OCRResult
            do {
                let image = try await VisionOCRService.runOffCooperativePool { () throws -> CGImage? in
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                        throw PicoDocsError.fileCorrupted
                    }
                    return Self.boundedImage(from: source, at: index)
                }
                try Task.checkCancellation()
                guard let image else {
                    frameTexts.append("")
                    continue
                }
                result = try await ocr.recognize(in: image, languages: nil)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if VisionOCRService.isCancellation(error) { throw CancellationError() }
                failures.append(index + 1)
                firstError = firstError ?? error
                frameTexts.append("")
                continue
            }
            try Task.checkCancellation()
            sources[index + 1] = result.source?.rawValue
            let page = try markdown.project(result, pageNumber: index + 1)
            if page.structured { structuredFrames.insert(index) }
            frameTexts.append(page.text)
        }

        if frameTexts.allSatisfy({ $0.isEmpty }), let firstError {
            throw firstError
        }
        guard frameTexts.contains(where: { !$0.isEmpty }) else {
            throw PicoDocsError.emptyDocument
        }

        let method = ocr is VisionOCRService ? "vision-ocr" : "ocr"
        var sections = Self.sections(from: frameTexts, filename: info.filename, extractionMethod: method, structuredFrames: structuredFrames)
        for i in sections.indices {
            if let method = sources[sections[i].pageRange?.lowerBound ?? 1] {
                sections[i].metadata["extractionMethod"] = method
            }
        }
        var converted = ConverterResult(title: info.filename, sections: sections)
        if !failures.isEmpty { converted.failedOCRPages = failures }
        return converted
    }

    static func sections(from frameTexts: [String], filename: String?, extractionMethod: String = "vision-ocr", structuredFrames: Set<Int> = []) -> [DocumentSection] {
        let sections: [DocumentSection]
        if frameTexts.count == 1 {
            sections = [DocumentSection(
                title: filename,
                kind: .body,
                markdown: frameTexts[0],
                metadata: ["extractionMethod": extractionMethod]
            )]
        } else {
            // One section per non-empty frame, carrying its 1-based page index so
            // multi-page sources stay individually addressable (like PDF pages).
            sections = frameTexts.enumerated().compactMap { index, text in
                text.isEmpty ? nil : DocumentSection(
                    kind: .body,
                    markdown: text,
                    pageRange: (index + 1)...(index + 1),
                    metadata: ["extractionMethod": extractionMethod]
                )
            }
        }
        let structuredIndices = Set(sections.indices.filter { index in
            structuredFrames.contains((sections[index].pageRange?.lowerBound ?? 1) - 1)
        })
        return MarkdownLiteral.escapeSectionBackslashes(sections, preservingMarkdownAt: structuredIndices)
    }

    /// Longest-side pixel cap for the decoded image. Mirrors the PDF OCR
    /// fallback's cap so an oversized scan / panorama / TIFF can't allocate an
    /// unbounded bitmap before recognition. Vision has ample detail at this size.
    private static let maxOCRPixelsPerSide = 4000

    /// Decodes frame `index` of `source` into a CGImage that is (a) bounded to
    /// `maxOCRPixelsPerSide` on its longer side and (b) rotated upright per its
    /// EXIF orientation.
    ///
    /// `CGImageSourceCreateThumbnailAtIndex` (vs. `…CreateImageAtIndex`) lets
    /// ImageIO downsample during decode — so a huge source never fully
    /// materializes — and `…WithTransform` bakes in the orientation tag, without
    /// which camera/phone scans would be OCR'd sideways and return no text.
    /// `…FromImageAlways` decodes from the full image rather than a small embedded
    /// EXIF thumbnail; images already under the cap come back at full resolution.
    private static func boundedImage(from source: CGImageSource, at index: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxOCRPixelsPerSide,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary)
    }
}
#endif
