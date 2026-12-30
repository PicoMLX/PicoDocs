//
//  WordprocessingMLExporter.swift
//  PicoDocs
//
//  The primary, all-platform DOCX writer: walks the shared Markdown block + inline
//  IR and emits a minimal-but-valid WordprocessingML package — the inverse of
//  `WordConverter`'s read. It is the round-trip oracle (export -> `WordConverter` ->
//  compare), and deliberately mirrors the exact markers `WordConverter` recognizes:
//  `w:pStyle w:val="Heading{N}"` for headings, `w:numPr` for list items,
//  `w:b`/`w:i` run properties for emphasis, `w:hyperlink r:id` for links, and
//  `a:blip r:embed` drawings for images.
//

import Foundation
#if canImport(ImageIO)
import ImageIO
#endif

public struct WordprocessingMLExporter: DocumentExporter {

    private let maximumDocumentBytes: Int
    public init() { maximumDocumentBytes = 32 * 1024 * 1024 }
    init(maximumDocumentBytes: Int) { self.maximumDocumentBytes = min(32 * 1024 * 1024, max(0, maximumDocumentBytes)) }

    struct DocumentXMLBudget {
        private(set) var remainingBytes: Int
        init(maximumBytes: Int) { remainingBytes = max(0, maximumBytes) }
        mutating func reserve(_ bytes: Int) throws {
            try Task.checkCancellation()
            guard bytes >= 0, bytes <= remainingBytes else {
                throw ExporterError.serializationFailed("DOCX document XML exceeds its reader-compatible limit")
            }
            remainingBytes -= bytes
        }
        mutating func reserveText(_ text: String) throws {
            for (index, scalar) in text.unicodeScalars.enumerated() {
                if index.isMultiple(of: 4096) { try Task.checkCancellation() }
                guard OOXMLPackageWriter.isValidXMLScalar(scalar) else { continue }
                let bytes = scalar == "&" ? 5 : (scalar == "<" || scalar == ">" ? 4 : scalar.utf8.count)
                // No escaped output exists until the complete text is admitted.
                guard bytes <= remainingBytes else {
                    throw ExporterError.serializationFailed("DOCX document XML exceeds its reader-compatible limit")
                }
                remainingBytes -= bytes
            }
            try Task.checkCancellation()
        }
    }

    public func accepts(_ format: ExportableFileType) -> Bool { format == .docx }

    public func write(_ result: ConverterResult, format: ExportableFileType) throws -> Data {
        try Task.checkCancellation()
        guard format == .docx else { throw ExporterError.notAccepted }
        try OfficeDocumentBlocks.validateInput(result)
        let sanitized = OOXMLPackageWriter.sanitizedDocument(result)
        guard !PicoDocsEngine.isEmptyForExport(sanitized) else { throw PicoDocsError.emptyDocument }
        let result = PicoDocsEngine.withSynthesizedImageReferences(sanitized)

        try Task.checkCancellation()
        let blocks = OfficeDocumentBlocks.parse(result)
        try Task.checkCancellation()
        guard !blocks.isEmpty else { throw PicoDocsError.emptyDocument }
        return try package(result, blocks: blocks)
    }

    func package(_ result: ConverterResult, blocks: [MarkdownBlock], document: Authoring.Document? = nil) throws -> Data {
        let images = try Self.imageIndex(result.sections)
        try Task.checkCancellation()
        let builder = Builder(images: images, blocks: blocks, maximumDocumentBytes: maximumDocumentBytes)
        if let style = document?.wordTableStyle, let palette = document?.palette { builder.tableDesign = (style, palette) }
        if let failure = builder.failure { throw failure }
        for (index, block) in blocks.enumerated() {
            try Task.checkCancellation()
            if let document, let special = document.special(index) {
                builder.appendSpecial(special)
            } else {
                builder.append(block)
            }
            if let failure = builder.failure { throw failure }
        }
        builder.finishRelationships()
        if let failure = builder.failure { throw failure }

        var pkg = try OOXMLPackageWriter()
        try pkg.addCoreProperties(result)
        var types = OOXMLPackageWriter.withCoreContentType(Self.contentTypes(mediaExtensions: builder.mediaExtensions, hasNumbering: builder.usedNumbering))
        var relationships = builder.relationships
        try document?.addFurniture(&pkg, types: &types, relationships: &relationships)
        try pkg.addXML("[Content_Types].xml", types)
        try pkg.addXML("_rels/.rels", OOXMLPackageWriter.withCoreRelationship(Self.rootRels))
        try pkg.addXML("word/styles.xml", document?.styles(Self.stylesXML) ?? Self.stylesXML)
        try pkg.addXML("word/document.xml", Self.documentXML(body: builder.body, section: document?.section ?? "<w:sectPr/>"))
        try pkg.addXML("word/_rels/document.xml.rels", Self.documentRels(relationships))
        if builder.usedNumbering {
            try pkg.addXML("word/numbering.xml", Self.numberingXML(usedBullet: builder.usedBullet, orderedNumIds: builder.orderedNumIds, continuationNumID: builder.continuationNumID))
        }
        for media in builder.media {
            try Task.checkCancellation()
            try pkg.addData("word/media/\(media.filename)", media.data)
        }
        return try pkg.data()
    }

    static func imageExtents(_ data: Data, metadata: [String: String] = [:]) -> (Int, Int) {
        let maximumWidth = 4_572_000.0, maximumHeight = 3_429_000.0
        func fit(_ width: Double, _ height: Double) -> (Int, Int) {
            let ratio = width / height
            if ratio >= maximumWidth / maximumHeight { return (Int(maximumWidth), max(1, Int((maximumWidth / ratio).rounded()))) }
            return (max(1, Int((maximumHeight * ratio).rounded())), Int(maximumHeight))
        }
        #if canImport(ImageIO)
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
           let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
           width.isFinite, height.isFinite, width > 0, height > 0 {
            return fit(width, height)
        }
        #endif
        let declared = Double(metadata["width"] ?? "").flatMap { width in
            Double(metadata["height"] ?? "").flatMap { OfficeImageDimensions.valid(width, $0) }
        }
        if let (width, height) = OfficeImageDimensions.read(data) ?? declared {
            return fit(width, height)
        }
        return (Int(maximumWidth), Int(maximumHeight))
    }

    // MARK: - Image index, from the .image sections

    /// A distinct embedded image: its bytes and the unique media part filename it
    /// will be written under (`word/media/<mediaFilename>`).
    private final class IndexedImage {
        let base64: String
        let mediaFilename: String
        let metadata: [String: String]
        let budget: OfficeMediaDecodeBudget
        private var attemptedDecode = false
        private var cachedData: Data?
        private var cachedExtents: (Int, Int)?
        var emitted = false
        init(base64: String, mediaFilename: String, metadata: [String: String], budget: OfficeMediaDecodeBudget) {
            self.base64 = base64; self.mediaFilename = mediaFilename; self.metadata = metadata; self.budget = budget
        }
        func decodedData() throws -> Data? {
            if !attemptedDecode { cachedData = try budget.decodeCandidate(base64); attemptedDecode = true }
            return cachedData
        }
        func extents(_ data: Data) -> (Int, Int) {
            if let cachedExtents { return cachedExtents }
            let value = WordprocessingMLExporter.imageExtents(data, metadata: metadata)
            cachedExtents = value; return value
        }
        func commitDecode() throws {
            guard !emitted, let data = cachedData else { return }
            try budget.reserve(data); emitted = true
        }
        func releaseUnusedDecode() {
            guard !emitted, cachedData != nil else { return }
            cachedData = nil; attemptedDecode = false
        }
    }

    /// Resolves an inline image reference to an embedded carrier. Keyed by full
    /// source path *and* by basename — the basename map only when unambiguous — so
    /// two carriers that share a basename (`charts/logo.png` vs `headers/logo.png`)
    /// stay distinct instead of one overwriting the other.
    private final class ImageIndex {
        let byPath: [String: [IndexedImage]]
        let byAlias: [String: [IndexedImage]]
        let byBasename: [String: [IndexedImage]]
        private enum Resolution { case found(IndexedImage), missing }
        private var resolvedPaths: [String: Resolution] = [:]
        private var resolvedBasenames: [String: Resolution] = [:]
        init(byPath: [String: [IndexedImage]], byAlias: [String: [IndexedImage]], byBasename: [String: [IndexedImage]]) {
            self.byPath = byPath; self.byAlias = byAlias; self.byBasename = byBasename
        }

        func lookup(_ source: String) throws -> IndexedImage? {
            func unique(_ candidates: [IndexedImage]) throws -> (image: IndexedImage?, ambiguous: Bool) {
                var match: IndexedImage?
                for candidate in candidates {
                    try Task.checkCancellation()
                    guard try candidate.decodedData() != nil else { continue }
                    if let match {
                        match.releaseUnusedDecode(); candidate.releaseUnusedDecode()
                        return (nil, true)
                    }
                    match = candidate
                }
                return (match, false)
            }
            func image(_ resolution: Resolution) -> IndexedImage? {
                if case .found(let value) = resolution { return value }
                return nil
            }
            if let exact = byPath[source] ?? byAlias[source] {
                // Exact registration is authoritative, including external URIs.
                if let cached = resolvedPaths[source] { return image(cached) }
                let result = try unique(exact).image
                resolvedPaths[source] = result.map(Resolution.found) ?? .missing
                return result
            }
            // Only local/package paths may use a basename alias. Preserve the
            // legacy Windows drive-path handling while rejecting URI schemes.
            let path = source.trimmingCharacters(in: .whitespacesAndNewlines)
            let drive = path.range(of: #"^[A-Za-z]:[\\/]"#, options: .regularExpression) != nil
            let scheme = path.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil
            guard !path.hasPrefix("//"), !path.hasPrefix("\\\\"), !scheme || drive else { return nil }
            let basename = WordprocessingMLExporter.portableBasename(source)
            guard let candidates = byBasename[basename] else { return nil }
            if let cached = resolvedBasenames[basename] { return image(cached) }
            let result = try unique(candidates).image
            resolvedBasenames[basename] = result.map(Resolution.found) ?? .missing
            return result
        }
    }

    private static func portableBasename(_ path: String) -> String {
        (path.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
    }

    private static func imageIndex(_ sections: [DocumentSection]) throws -> ImageIndex {
        var byPath: [String: [IndexedImage]] = [:]
        var byAlias: [String: [IndexedImage]] = [:]
        var byBasename: [String: [IndexedImage]] = [:]
        var usedFilenames: Set<String> = []
        var nextFilenameSuffix: [String: Int] = [:]
        let budget = OfficeMediaDecodeBudget()

        for section in sections where section.kind == .image {
            try Task.checkCancellation()
            guard let base64 = section.metadata["base64"], !base64.isEmpty else { continue }

            // The carrier's display name (basename of the source path, else title).
            let name = [section.sourcePath, section.title].compactMap { $0 }.first { !$0.isEmpty }.map(portableBasename)
            // A recognized MIME declaration is authoritative over a conflicting
            // display-name extension; retain equivalent aliases (e.g. jpg/jpeg).
            let mime = section.metadata["mimeType"]
            var ext = (name as NSString?)?.pathExtension.lowercased() ?? ""
            let declaredExtension = OfficeMediaType.fileExtension(forMIME: mime ?? "")
            if declaredExtension != "bin", OfficeMediaType.mimeType(forExtension: declaredExtension) != OfficeMediaType.mimeType(forExtension: ext) {
                ext = declaredExtension
            } else if OfficeMediaType.mimeType(forExtension: ext) == "application/octet-stream" { ext = declaredExtension }
            let stem = (name as NSString?)?.deletingPathExtension ?? ""

            // Allocate a unique media filename (suffix on basename collisions) so
            // distinct images never share one `word/media/<file>` part.
            let invalidFilename = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: ":\\/?*<>|\""))
            let safeStem = String(stem.unicodeScalars.map { invalidFilename.contains($0) ? "_" : Character($0) }).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let base = safeStem.isEmpty ? "image\(usedFilenames.count + 1)" : safeStem
            if ext.unicodeScalars.contains(where: invalidFilename.contains) { ext = OfficeMediaType.fileExtension(forMIME: mime ?? "") }
            var mediaFilename = "\(base).\(ext)"
            let identity = mediaFilename.lowercased()
            var n = nextFilenameSuffix[identity, default: 2]
            while usedFilenames.contains(mediaFilename.lowercased()) {
                mediaFilename = "\(base)-\(n).\(ext)"
                n += 1
            }
            nextFilenameSuffix[identity] = n
            usedFilenames.insert(mediaFilename.lowercased())

            let image = IndexedImage(base64: base64, mediaFilename: mediaFilename, metadata: section.metadata, budget: budget)
            let originalIdentity = [section.sourcePath, section.title].compactMap({ $0 }).first(where: { !$0.isEmpty })
            if let identity = originalIdentity { byPath[identity, default: []].append(image) }
            if let alias = section.metadata["markdownReference"], !alias.isEmpty, alias != originalIdentity {
                byAlias[alias, default: []].append(image)
            }
            if let name, !name.isEmpty {
                byBasename[name, default: []].append(image)
            }
        }
        return ImageIndex(byPath: byPath, byAlias: byAlias, byBasename: byBasename)
    }

    /// Reserve a conservative serialized size before escaping drawing strings.
    /// The fixed markup is below 1 KiB, and attribute escaping expands at most
    /// sixfold. A filename occurs twice; the description occurs once.
    struct DrawingBudget {
        private var remaining: Int
        init(maximumBytes: Int = 16 * 1024 * 1024) { remaining = maximumBytes }
        mutating func reserve(filename: String, alt: String, additionalBytes: Int = 0) throws {
            let names = filename.utf8.count, description = alt.utf8.count
            guard additionalBytes >= 0, additionalBytes <= remaining, remaining - additionalBytes >= 1024, names <= (remaining - additionalBytes - 1024) / 12 else {
                throw ExporterError.serializationFailed("DOCX drawing markup exceeds its 16 MiB budget")
            }
            let fixed = 1024 + names * 12 + additionalBytes
            guard description <= (remaining - fixed) / 6 else {
                throw ExporterError.serializationFailed("DOCX drawing markup exceeds its 16 MiB budget")
            }
            remaining -= fixed + description * 6
        }
    }

    // MARK: - Builder

    /// Accumulates body XML, relationships, and media as blocks are appended.
    /// A reference type because it threads shared id counters through the inline
    /// recursion.
    private final class Builder {
        private(set) var body = ""
        private(set) var failure: Error?
        private(set) var relationships = RelationshipStore()
        private(set) var media: [(filename: String, data: Data)] = []
        private(set) var mediaExtensions: Set<String> = []
        private(set) var usedBullet = false
        private(set) var continuationNumID: Int?
        private(set) var orderedNumIds: [(id: Int, level: Int, start: Int)] = []

        /// Numbering is needed when any list (bullet or ordered) was emitted.
        var usedNumbering: Bool { usedBullet || !orderedNumIds.isEmpty }

        private var documentBudget: DocumentXMLBudget
        private let images: ImageIndex
        private var relCounter = 0
        private var numberingRelAdded = false
        private var drawingCounter = 0
        private var drawingBudget = DrawingBudget()
        var tableDesign: (Authoring.WordTableStyle, Authoring.Theme)?
        private var remainingTableStructure = 64 * 1024 * 1024
        private var externalLinkRelationships: [String: String] = [:]
        private var emittedMediaRel: [String: String] = [:]   // media filename -> relID
        private var nextOrderedNumId = 2                       // 1 is reserved for bullets

        struct Relationship { let id: String; let type: String; let target: String; let external: Bool }

        private var headingBookmarks: [String] = []
        private var fragmentBookmarks: [String: String] = [:]
        private var headingIndex = 0

        init(images: ImageIndex, blocks: [MarkdownBlock], maximumDocumentBytes: Int) {
            self.images = images
            documentBudget = DocumentXMLBudget(maximumBytes: maximumDocumentBytes)
            do { try documentBudget.reserve(WordprocessingMLExporter.documentXML(body: "").utf8.count) }
            catch { failure = error; return }
            guard checkCancellation() else { return }
            let titles = blocks.compactMap { block -> String? in
                guard checkCancellation(), case .heading(_, let text) = block else { return nil }
                return MarkdownInlineParser.parse(text).plainText
            }
            for slug in MarkdownHeadingAnchors.slugs(titles) {
                guard checkCancellation() else { return }
                // Generated names are short and valid even for Unicode headings.
                let name = "heading_\(headingBookmarks.count + 1)"
                headingBookmarks.append(name)
                fragmentBookmarks[slug] = name
            }
        }

        /// Nonthrowing builder callbacks retain cancellation for the throwing writer.
        private func checkCancellation() -> Bool {
            guard failure == nil else { return false }
            do { try Task.checkCancellation(); return true }
            catch { failure = error; return false }
        }

        private func markup(_ fragment: String) -> String {
            guard checkCancellation() else { return "" }
            do { try documentBudget.reserve(fragment.utf8.count); return fragment }
            catch { failure = error; return "" }
        }

        private func addRelationship(_ relation: Relationship) {
            guard checkCancellation() else { return }
            do { try relationships.add(id: relation.id, type: relation.type, target: relation.target, external: relation.external) }
            catch { failure = error }
        }

        private func nextRelID() -> String { relCounter += 1; return "rId\(relCounter)" }

        func appendSpecial(_ xml: String) { body += markup(xml) }

        func append(_ block: MarkdownBlock) {
            guard checkCancellation() else { return }
            switch block {
            case .heading(let level, let text):
                let pPr = "<w:pPr><w:pStyle w:val=\"Heading\(min(max(level, 1), 6))\"/></w:pPr>"
                let bookmark = headingBookmarks[headingIndex]
                let id = headingIndex
                headingIndex += 1
                body += paragraph(pPr: pPr, content: markup("<w:bookmarkStart w:id=\"\(id)\" w:name=\"\(bookmark)\"/>") + inlineRuns(text) + markup("<w:bookmarkEnd w:id=\"\(id)\"/>"))

            case .paragraph(let text):
                body += paragraph(pPr: "", content: inlineRuns(text))

            case .code(let code):
                // One paragraph, hard line breaks between lines, monospace runs.
                let lines = code.components(separatedBy: "\n")
                var content = ""
                for (i, line) in lines.enumerated() {
                    guard checkCancellation() else { return }
                    if i > 0 { content += markup("<w:r><w:br/></w:r>") }
                    content += textRun(line, bold: false, italic: false, monospace: true)
                }
                body += paragraph(pPr: "<w:pPr><w:pStyle w:val=\"PicoCodeBlock\"/></w:pPr>", content: content)

            case .blockquote(let lines):
                let segments = DocumentRenderer.quoteDisplaySegments(lines)
                let pPr = "<w:pPr><w:pStyle w:val=\"Quote\"/></w:pPr>"
                let separator = "<w:r><w:br/></w:r>"
                do { try documentBudget.reserve(max(0, segments.count - 1) * separator.utf8.count) }
                catch { failure = error; return }
                let content = segments.map(inlineRuns).joined(separator: separator)
                body += paragraph(pPr: pPr, content: content)

            case .list(let list):
                appendList(list)

            case .table(let rows):
                body += table(rows)

            case .rule:
                // A bottom-bordered empty paragraph, recognized by WordConverter.
                body += markup("<w:p><w:pPr><w:pBdr><w:bottom w:val=\"single\" w:sz=\"6\" w:space=\"1\" w:color=\"auto\"/></w:pBdr></w:pPr></w:p>")
            }
        }

        private func appendList(_ list: MarkdownList, level: Int = 0) {
            guard checkCancellation() else { return }
            guard level <= 8 else {
                failure = ExporterError.serializationFailed("DOCX supports at most nine native list levels")
                return
            }
            var numId = 1
            var expected = list.items.first?.number ?? 1
            func allocate(_ start: Int) -> Int? {
                // Each serialized instance is under 256 bytes even with Int.max
                // starts. This cap leaves ample room under the 8 MiB part limit
                // for all nine levels, bullet and markerless definitions.
                guard orderedNumIds.count < 16_384 else {
                    failure = ExporterError.serializationFailed("DOCX exceeds 16,384 ordered-list numbering instances")
                    return nil
                }
                let id = nextOrderedNumId
                nextOrderedNumId += 1
                orderedNumIds.append((id, level, start))
                return id
            }
            if list.ordered {
                guard let id = allocate(expected) else { return }
                numId = id
            } else { usedBullet = true }
            for item in list.items {
                guard checkCancellation() else { return }
                if let number = item.number, number != expected {
                    guard let id = allocate(number) else { return }
                    numId = id
                }
                if let number = item.number { expected = min(number, Int.max - 1) + 1 }
                for (index, content) in item.content.enumerated() {
                    guard checkCancellation() else { return }
                    switch content {
                    case .text(let text):
                        if index > 0, continuationNumID == nil {
                            continuationNumID = nextOrderedNumId
                            nextOrderedNumId += 1
                        }
                        let pPr = index == 0
                            ? "<w:pPr><w:pStyle w:val=\"PicoListItem\"/><w:numPr><w:ilvl w:val=\"\(level)\"/><w:numId w:val=\"\(numId)\"/></w:numPr></w:pPr>"
                            : "<w:pPr><w:pStyle w:val=\"PicoListContinuation\"/><w:numPr><w:ilvl w:val=\"\(level)\"/><w:numId w:val=\"\(continuationNumID!)\"/></w:numPr><w:ind w:left=\"\((level + 1) * 720)\"/></w:pPr>"
                        body += paragraph(pPr: pPr, content: inlineRuns(text))
                    case .list(let child): appendList(child, level: level + 1)
                    }
                }
            }
        }

        /// Allocates the numbering relationship once, after the body is built.
        func finishRelationships() {
            addRelationship(Relationship(id: nextRelID(), type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles", target: "styles.xml", external: false))
            guard usedNumbering, !numberingRelAdded else { return }
            numberingRelAdded = true
            addRelationship(Relationship(
                id: nextRelID(),
                type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering",
                target: "numbering.xml",
                external: false
            ))
        }

        // MARK: Inline

        private func inlineRuns(_ markdown: String) -> String {
            guard checkCancellation() else { return "" }
            let nodes = MarkdownInlineParser.parse(markdown)
            guard checkCancellation() else { return "" }
            return renderRuns(nodes, bold: false, italic: false)
        }

        private func renderRuns(_ nodes: [MarkdownInline], bold: Bool, italic: Bool) -> String {
            var out = ""
            for node in nodes {
                guard checkCancellation() else { return out }
                switch node {
                case .text(let s):
                    out += textRun(s, bold: bold, italic: italic, monospace: false)
                case .lineBreak(let hard):
                    out += hard ? markup("<w:r><w:br/></w:r>") : textRun(" ", bold: bold, italic: italic, monospace: false)
                case .code(let s):
                    for (index, line) in s.components(separatedBy: "\n").enumerated() {
                        guard checkCancellation() else { return out }
                        if index > 0 { out += markup("<w:r><w:br/></w:r>") }
                        out += textRun(line, bold: bold, italic: italic, monospace: true)
                    }
                case .strong(let children):
                    out += renderRuns(children, bold: true, italic: italic)
                case .emphasis(let children):
                    out += renderRuns(children, bold: bold, italic: true)
                case .link(let label, let destination):
                    guard !destination.isEmpty, DocumentRenderer.isSafeURL(destination, isImage: false) else {
                        out += renderRuns(label, bold: bold, italic: italic)
                        continue
                    }
                    if destination.hasPrefix("#") {
                        let fragment = String(destination.dropFirst())
                        if let bookmark = fragmentBookmarks[fragment.removingPercentEncoding ?? fragment] {
                            out += markup("<w:hyperlink w:anchor=\"\(bookmark)\">") + renderRuns(label, bold: bold, italic: italic) + markup("</w:hyperlink>")
                        } else {
                            // A missing local target cannot become an external URI.
                            out += renderRuns(label, bold: bold, italic: italic)
                        }
                        continue
                    }
                    let id: String
                    if let existing = externalLinkRelationships[destination] { id = existing }
                    else {
                        id = nextRelID()
                        addRelationship(Relationship(
                            id: id,
                            type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink",
                            target: destination,
                            external: true
                        ))
                        guard checkCancellation() else { return out }
                        externalLinkRelationships[destination] = id
                    }
                    out += markup("<w:hyperlink r:id=\"\(id)\">") + renderRuns(label, bold: bold, italic: italic) + markup("</w:hyperlink>")
                case .image(let alt, let source):
                    out += imageRun(alt: alt, source: source) ?? textRun(node.plainText, bold: bold, italic: italic, monospace: false)
                case .footnoteReference(let fid):
                    // Keep textual footnotes paired using explicit marker provenance.
                    let id = MarkdownInlineParser.unescape(fid).replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "]", with: "\\]")
                    out += serializedText("[^" + id + "]", properties: "<w:rPr><w:rStyle w:val=\"PicoFootnoteMarker\"/></w:rPr>")
                }
            }
            return out
        }

        /// Emits a drawing run for an image whose bytes we hold. Returns nil when the
        /// reference isn't a known image (e.g. an external URL), so the caller falls
        /// back to alt text.
        ///
        /// - Resolves the carrier via the index (full path, else unambiguous basename),
        ///   which already assigned it a unique, correctly-typed media filename.
        /// - Packages and relates each distinct media file exactly once, reusing the
        ///   relationship for repeated references so the OOXML package can't end up
        ///   with duplicate `word/media/<file>` parts.
        /// - Writes the Markdown alt text into `wp:docPr/@descr`, which
        ///   `WordConverter.imageAltText` reads first, so meaningful alt text survives
        ///   the round-trip instead of collapsing to the filename.
        private func imageRun(alt: String, source: String) -> String? {
            guard checkCancellation() else { return nil }
            do { return try checkedImageRun(alt: alt, source: source) }
            catch { failure = error; return nil }
        }

        private func checkedImageRun(alt: String, source: String) throws -> String? {
            try Task.checkCancellation()
            guard let image = try images.lookup(source), let data = try image.decodedData() else { return nil }
            let filename = image.mediaFilename
            let ext = (filename as NSString).pathExtension.lowercased()
            try drawingBudget.reserve(filename: filename, alt: alt, additionalBytes: ext == "svg" ? 256 : 0)

            // One media part + one relationship per distinct file; reuse for repeats.
            let relID: String
            if let existing = emittedMediaRel[filename] {
                relID = existing
            } else {
                try image.commitDecode()
                mediaExtensions.insert(ext)
                media.append((filename, data))
                relID = nextRelID()
                addRelationship(Relationship(
                    id: relID,
                    type: "http://schemas.openxmlformats.org/officeDocument/2006/relationships/image",
                    target: "media/\(filename.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? filename)",
                    external: false
                ))
                if let failure { throw failure }
                emittedMediaRel[filename] = relID
            }

            // Each drawing needs a unique non-visual id, even when reusing media.
            drawingCounter += 1
            let docPrID = drawingCounter
            let name = OOXMLPackageWriter.escapeAttribute(filename)
            let descr = alt.isEmpty ? "" : " descr=\"\(OOXMLPackageWriter.escapeAttribute(alt))\""
            // Fit the intrinsic aspect ratio inside the existing 5 × 3.75-inch box.
            let (cx, cy) = image.extents(data)
            // Office 2019+ consumes SVG through this extension. Do not label SVG
            // bytes as a raster blip or synthesize a blank raster fallback.
            let blip = ext == "svg"
                ? "<a:blip><a:extLst><a:ext uri=\"{96DAC541-7B7A-43D3-8B79-37D633B846F1}\"><asvg:svgBlip xmlns:asvg=\"http://schemas.microsoft.com/office/drawing/2016/SVG/main\" r:embed=\"\(relID)\"/></a:ext></a:extLst></a:blip>"
                : "<a:blip r:embed=\"\(relID)\"/>"
            return markup(WordprocessingMLExporter.inlinePicture(cx:cx,cy:cy,docPrID:docPrID,name:name,descr:descr,blip:blip))
        }

        // MARK: Table

        private func table(_ rows: [[String]]) -> String {
            guard checkCancellation(), !rows.isEmpty else { return "" }
            let columns = rows.map(\.count).max() ?? 0
            guard columns > 0 else { return "" }
            // Reserve the padded rectangle before grid/cell strings are built.
            // Source delimiters alone cannot bound synthesized missing cells.
            // 256 bytes covers fixed cell/paragraph/grid XML and cell storage;
            // the shared input preflight separately charges source text.
            guard columns <= remainingTableStructure / 256,
                  rows.count <= remainingTableStructure / 256 / columns else {
                failure = ExporterError.serializationFailed("DOCX table structure exceeds its 64 MiB budget")
                return ""
            }
            remainingTableStructure -= rows.count * columns * 256
            if let (style, palette) = tableDesign {
                let widths = style.widths(columns)
                var out = markup(style.opening(widths, palette))
                for (index,row) in rows.enumerated() {
                    guard checkCancellation() else { return "" }
                    out += markup(index == 0 && style.repeatHeader != false ? "<w:tr><w:trPr><w:tblHeader/></w:trPr>" : "<w:tr>")
                    for column in 0..<columns {
                        let cell = column < row.count ? row[column] : ""
                        out += markup(style.cell(widths[column], index, palette))
                        out += cellParagraph(cell, header: index == 0) + markup("</w:tc>")
                    }
                    out += markup("</w:tr>")
                }
                return out + markup("</w:tbl>")
            }
            let borders = """
            <w:tblBorders>\
            <w:top w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
            <w:left w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
            <w:bottom w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
            <w:right w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
            <w:insideH w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
            <w:insideV w:val="single" w:sz="4" w:space="0" w:color="auto"/>\
            </w:tblBorders>
            """
            let prefix = "<w:tbl><w:tblPr><w:tblW w:w=\"0\" w:type=\"auto\"/>" + borders + "</w:tblPr><w:tblGrid>"
            let gridColumn = "<w:gridCol w:w=\"2000\"/>"
            do { try documentBudget.reserve(prefix.utf8.count + columns * gridColumn.utf8.count + "</w:tblGrid>".utf8.count) }
            catch { failure = error; return "" }
            let grid = String(repeating: gridColumn, count: columns)
            var out = prefix + grid + "</w:tblGrid>"
            for row in rows {
                guard checkCancellation() else { return "" }
                out += markup("<w:tr>")
                for col in 0..<columns {
                    if col.isMultiple(of: 64), !checkCancellation() { return "" }
                    let cell = col < row.count ? row[col] : ""
                    out += markup("<w:tc><w:tcPr><w:tcW w:w=\"0\" w:type=\"auto\"/></w:tcPr>") + cellParagraph(cell) + markup("</w:tc>")
                }
                out += markup("</w:tr>")
            }
            out += markup("</w:tbl>")
            return out
        }

        /// A table cell paragraph. `<br>` separators become hard line breaks; each
        /// segment is parsed for inline emphasis/links so `**x**` etc. round-trip.
        private func cellParagraph(_ cell: String, header: Bool = false) -> String {
            guard checkCancellation() else { return "" }
            let nodes = MarkdownInlineParser.parse(cell, tableCell: true)
            guard checkCancellation() else { return "" }
            let content = renderRuns(nodes, bold: header, italic: false)
            let spacing = tableDesign == nil ? "" : #"<w:pPr><w:spacing w:after="60"/><w:ind w:left="60" w:right="80"/></w:pPr>"#
            return paragraph(pPr: spacing, content: content)
        }

        // MARK: Run/paragraph primitives

        private func paragraph(pPr: String, content: String) -> String {
            let prefix = markup("<w:p>" + pPr), suffix = markup("</w:p>")
            guard checkCancellation() else { return "" }
            return prefix + content + suffix
        }

        private func textRun(_ text: String, bold: Bool, italic: Bool, monospace: Bool) -> String {
            guard checkCancellation() else { return "" }
            return serializedText(text, properties: runProperties(bold: bold, italic: italic, monospace: monospace))
        }

        private func serializedText(_ text: String, properties: String) -> String {
            guard checkCancellation() else { return "" }
            let prefix = "<w:r>" + properties + "<w:t xml:space=\"preserve\">", suffix = "</w:t></w:r>"
            do {
                try documentBudget.reserve(prefix.utf8.count + suffix.utf8.count)
                try documentBudget.reserveText(text)
            } catch { failure = error; return "" }
            return prefix + OOXMLPackageWriter.escape(text) + suffix
        }

        private func runProperties(bold: Bool, italic: Bool, monospace: Bool) -> String {
            var inner = ""
            if monospace { inner += "<w:rStyle w:val=\"PicoCode\"/><w:rFonts w:ascii=\"Consolas\" w:hAnsi=\"Consolas\" w:cs=\"Consolas\"/>" }
            if bold { inner += "<w:b/>" }
            if italic { inner += "<w:i/>" }
            return inner.isEmpty ? "" : "<w:rPr>\(inner)</w:rPr>"
        }
    }

    // MARK: - Package parts

    private static let rootRels = OOXMLPackageWriter.xmlDeclaration + """
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
    <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>\
    </Relationships>
    """

    private static func contentTypes(mediaExtensions: Set<String>, hasNumbering: Bool) -> String {
        var defaults = """
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>
        """
        for ext in mediaExtensions.sorted() where ext != "xml" && ext != "rels" {
            defaults += "<Default Extension=\"\(OOXMLPackageWriter.escapeAttribute(ext))\" ContentType=\"\(OfficeMediaType.mimeType(forExtension: ext))\"/>"
        }
        var overrides = "<Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/>"
        overrides += "<Override PartName=\"/word/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml\"/>"
        if hasNumbering {
            overrides += "<Override PartName=\"/word/numbering.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml\"/>"
        }
        return OOXMLPackageWriter.xmlDeclaration + """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\(defaults)\(overrides)</Types>
        """
    }

    private static func documentXML(body: String, section: String = "<w:sectPr/>") -> String {
        OOXMLPackageWriter.xmlDeclaration + """
        <w:document \
        xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" \
        xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" \
        xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
        xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture">\
        <w:body>\(body)\(section)</w:body></w:document>
        """
    }

    /// Retain only admitted serialized relationships, with limits enforced before
    /// target normalization, escaping, or insertion into the builder's ID maps.
    struct RelationshipStore {
        private(set) var xml = ""
        private(set) var count = 0
        private var remainingBytes: Int
        private let maximumCount: Int
        init(maximumBytes: Int = 8 * 1024 * 1024, maximumCount: Int = 65_536) {
            remainingBytes = max(0, maximumBytes - 1024) // XML declaration/root wrapper
            self.maximumCount = max(0, maximumCount)
        }
        mutating func add(id: String, type: String, target: String, external: Bool) throws {
            let sourceBytes = id.utf8.count + type.utf8.count + target.utf8.count
            guard count < maximumCount, sourceBytes <= remainingBytes / 18 else {
                throw ExporterError.serializationFailed("DOCX relationships exceed the supported budget")
            }
            let target = external ? OOXMLPackageWriter.relationshipURI(target) : target
            let mode = external ? " TargetMode=\"External\"" : ""
            let fragment = "<Relationship Id=\"\(OOXMLPackageWriter.escapeAttribute(id))\" Type=\"\(OOXMLPackageWriter.escapeAttribute(type))\" Target=\"\(OOXMLPackageWriter.escapeAttribute(target))\"\(mode)/>"
            guard fragment.utf8.count <= remainingBytes else {
                throw ExporterError.serializationFailed("DOCX relationships exceed the supported budget")
            }
            remainingBytes -= fragment.utf8.count; count += 1
            xml += fragment
        }
    }

    private static func documentRels(_ relationships: RelationshipStore) -> String {
        OOXMLPackageWriter.xmlDeclaration + """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(relationships.xml)</Relationships>
        """
    }

    private static var stylesXML: String {
        var styles = "<w:style w:type=\"paragraph\" w:default=\"1\" w:styleId=\"Normal\"><w:name w:val=\"Normal\"/></w:style>"
        for level in 1...6 {
            styles += "<w:style w:type=\"paragraph\" w:styleId=\"Heading\(level)\"><w:name w:val=\"heading \(level)\"/><w:basedOn w:val=\"Normal\"/><w:pPr><w:keepNext/><w:spacing w:before=\"240\" w:after=\"120\"/><w:outlineLvl w:val=\"\(level - 1)\"/></w:pPr><w:rPr><w:b/><w:sz w:val=\"\(40 - level * 2)\"/></w:rPr></w:style>"
        }
        styles += "<w:style w:type=\"paragraph\" w:styleId=\"PicoListItem\"><w:name w:val=\"List Item\"/><w:basedOn w:val=\"Normal\"/></w:style>"
        styles += "<w:style w:type=\"paragraph\" w:styleId=\"PicoListContinuation\"><w:name w:val=\"List Continuation\"/><w:basedOn w:val=\"Normal\"/></w:style>"
        styles += "<w:style w:type=\"paragraph\" w:styleId=\"Quote\"><w:name w:val=\"Quote\"/><w:basedOn w:val=\"Normal\"/><w:pPr><w:ind w:left=\"720\" w:right=\"720\"/></w:pPr><w:rPr><w:i/></w:rPr></w:style>"
        styles += "<w:style w:type=\"paragraph\" w:styleId=\"PicoCodeBlock\"><w:name w:val=\"Code Block\"/><w:basedOn w:val=\"Normal\"/><w:pPr><w:spacing w:before=\"0\" w:after=\"0\"/></w:pPr><w:rPr><w:rFonts w:ascii=\"Consolas\" w:hAnsi=\"Consolas\"/></w:rPr></w:style>"
        styles += "<w:style w:type=\"character\" w:styleId=\"PicoFootnoteMarker\"><w:name w:val=\"Footnote Marker\"/></w:style>"
        styles += "<w:style w:type=\"character\" w:styleId=\"PicoCode\"><w:name w:val=\"Inline Code\"/><w:rPr><w:rFonts w:ascii=\"Consolas\" w:hAnsi=\"Consolas\"/></w:rPr></w:style>"
        return OOXMLPackageWriter.xmlDeclaration + "<w:styles xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\">\(styles)</w:styles>"
    }

    /// Builds `numbering.xml` for the lists that were actually emitted. Bullets map
    /// to a single shared instance (`numId` 1); every ordered list gets its own
    /// `numId` over a shared decimal abstract definition, each with a `startOverride`
    /// of 1 so Word restarts separate lists instead of continuing the count.
    private static func numberingXML(usedBullet: Bool, orderedNumIds: [(id: Int, level: Int, start: Int)], continuationNumID: Int?) -> String {
        func levels(ordered: Bool) -> String {
            (0..<9).map { level in
                "<w:lvl w:ilvl=\"\(level)\"><w:start w:val=\"1\"/><w:numFmt w:val=\"\(ordered ? "decimal" : "bullet")\"/><w:suff w:val=\"space\"/><w:lvlText w:val=\"\(ordered ? "%\(level + 1)." : "•")\"/><w:pPr><w:ind w:left=\"\((level + 1) * 720)\" w:hanging=\"360\"/></w:pPr></w:lvl>"
            }.joined()
        }
        var definitions = "", instances = ""
        if usedBullet { definitions += "<w:abstractNum w:abstractNumId=\"0\">\(levels(ordered: false))</w:abstractNum>"; instances += "<w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num>" }
        if !orderedNumIds.isEmpty {
            definitions += "<w:abstractNum w:abstractNumId=\"1\">\(levels(ordered: true))</w:abstractNum>"
            for instance in orderedNumIds {
                instances += "<w:num w:numId=\"\(instance.id)\"><w:abstractNumId w:val=\"1\"/><w:lvlOverride w:ilvl=\"\(instance.level)\"><w:startOverride w:val=\"\(instance.start)\"/></w:lvlOverride></w:num>"
            }
        }
        if let continuationNumID {
            let markerless = (0..<9).map { level in
                "<w:lvl w:ilvl=\"\(level)\"><w:numFmt w:val=\"none\"/><w:suff w:val=\"space\"/><w:lvlText w:val=\"\"/><w:pPr><w:ind w:left=\"\((level + 1) * 720)\"/></w:pPr></w:lvl>"
            }.joined()
            definitions += "<w:abstractNum w:abstractNumId=\"2\">\(markerless)</w:abstractNum>"
            instances += "<w:num w:numId=\"\(continuationNumID)\"><w:abstractNumId w:val=\"2\"/></w:num>"
        }
        return OOXMLPackageWriter.xmlDeclaration + "<w:numbering xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\">\(definitions)\(instances)</w:numbering>"
    }
}


extension WordprocessingMLExporter {
    static func inlinePicture(cx:Int, cy:Int, docPrID:Int, name:String, descr:String, blip:String) -> String {
            return """
            <w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0">\
            <wp:extent cx="\(cx)" cy="\(cy)"/>\
            <wp:docPr id="\(docPrID)" name="\(name)"\(descr)/>\
            <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">\
            <pic:pic><pic:nvPicPr><pic:cNvPr id="\(docPrID)" name="\(name)"/><pic:cNvPicPr/></pic:nvPicPr>\
            <pic:blipFill>\(blip)<a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
            <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm>\
            <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr></pic:pic>\
            </a:graphicData></a:graphic></wp:inline></w:drawing></w:r>
            """
    }
}
