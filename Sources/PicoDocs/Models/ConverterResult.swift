//
//  ConverterResult.swift
//  PicoDocs
//
//  The canonical, structured output of a `DocumentConverter`. Rendering to a
//  specific `ExportFileType` (Markdown, plaintext, …) is the renderer's job —
//  converters always produce this structured form.
//

import Foundation

public struct ConverterResult: Sendable, Equatable, Codable {

    /// Document title, if the source provided one.
    public var title: String?

    /// Document author, if the source provided one.
    public var author: String?

    /// Cover image data (e.g. EPUB cover), if any.
    public var cover: Data?

    /// The document's content as ordered, provenance-carrying sections.
    public var sections: [DocumentSection]

    /// One-based PDF page or TIFF frame numbers whose recognition threw.
    /// Omitted for successful conversions and older encoded results.
    public var failedOCRPages: [Int]?

    public init(
        title: String? = nil,
        author: String? = nil,
        cover: Data? = nil,
        sections: [DocumentSection] = []
    ) {
        self.title = title
        self.author = author
        self.cover = cover
        self.sections = sections
    }

    /// Convenience: the whole document as a single Markdown string.
    ///
    /// `.image` sections are excluded: they're extracted byte carriers (their
    /// data lives in `metadata`) and are already referenced inline by the body,
    /// so including them here would render a duplicate trailing image.
    public func markdown() -> String {
        sections.lazy.filter { $0.kind != .image }.map(\.markdown).joined(separator: "\n\n")
    }
}
