//
//  PlainTextConverter.swift
//  PicoDocs
//
//  Generic fallback converter. Decodes the input as text and emits it as a
//  single Markdown body section. Registered at generic priority so it only runs
//  after more specific converters decline. (CSV has its own structure-aware
//  CSVConverter; a structured JSON/XML converter may follow — for now those fall
//  through to here as text.)
//

import Foundation

public struct PlainTextConverter: DocumentConverter {

    public init() {}

    public func accepts(_ info: StreamInfo) -> Bool {
        switch info.detectedFormat {
        case .plainText, .json, .xml:
            return true
        default:
            // Only accept formats positively identified as text. In particular
            // reject .unknown, which can be a NUL-containing binary blob made of
            // otherwise-valid UTF-8 bytes — decoding it would emit garbage into
            // downstream conversion / RAG pipelines.
            return false
        }
    }

    public func convert(_ data: Data, info: StreamInfo) async throws -> ConverterResult {
        let encoding = info.charset ?? .utf8
        // Try the declared encoding, falling back to UTF-8 only when it differs.
        let decoded = TextEncoding.decode(data, encoding: encoding)
            ?? (encoding != .utf8 ? String(data: data, encoding: .utf8) : nil)
        guard let text = decoded else {
            // Not decodable as text — defer to another converter.
            throw ConverterError.notAccepted
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PicoDocsError.emptyDocument
        }
        // Explicit Markdown is already canonical; other text sources carry
        // literal backslashes that must survive the renderer's escape decoder.
        // Other punctuation follows the shared Markdown grammar, including list
        // markers, thematic breaks, headings, and code fences.
        let ext = (info.fileExtension ?? info.filename.map { ($0 as NSString).pathExtension } ?? "").lowercased()
        let mime = info.mimeType?.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
        let isMarkdown = ["md", "markdown", "mdown", "mkd", "mkdn"].contains(ext)
            || mime == "text/markdown" || mime == "text/x-markdown"
        let markdown = isMarkdown ? text : MarkdownLiteral.escapeLiteralMath(MarkdownLiteral.escapeBackslashes(text))
        let section = DocumentSection(title: info.filename, kind: .body, markdown: markdown)
        return ConverterResult(title: info.filename, sections: [section])
    }
}
