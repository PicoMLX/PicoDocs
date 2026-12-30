//
//  PPTXExporter.swift
//  PicoDocs
//
//  Hand-rolled PresentationML (PPTX) writer on `OOXMLPackageWriter`. One slide per
//  top-level heading (level 1–2): the heading is the title placeholder, the
//  following blocks become body text. Explicit `.slide` sections (from a future
//  presentation reader) map one section per slide.
//
//  PPTX is the strictest minimal OOXML package — it requires a slide master, a
//  layout, and a theme even for plain text — so those parts are fixed templates
//  (`PPTXTemplates`). There is no in-repo PPTX *reader*, so this is validated by
//  structural/golden tests (slide count, title text) rather than round-trip.
//  Images are rendered as their alt text on slides for now (no `<p:pic>` embedding).
//

import Foundation

public struct PPTXExporter: DocumentExporter {

    public init() {}

    public func accepts(_ format: ExportableFileType) -> Bool { format == .pptx }

    public func write(_ result: ConverterResult, format: ExportableFileType) throws -> Data {
        guard format == .pptx else { throw ExporterError.notAccepted }
        try OfficeDocumentBlocks.validateInput(result, includesNativeNotes: true)
        let sanitized = OOXMLPackageWriter.sanitizedDocument(result)
        guard !PicoDocsEngine.isEmptyForExport(sanitized) else { throw PicoDocsError.emptyDocument }
        let result = PicoDocsEngine.withSynthesizedImageReferences(sanitized)

        try Task.checkCancellation()
        let slides = try Self.slides(from: result)
        if !result.sections.contains(where: { $0.kind == .slide || $0.slideNumber != nil }),
           !slides.contains(where: { !$0.title.isEmpty || !$0.body.isEmpty }) {
            throw PicoDocsError.emptyDocument
        }
        guard slides.allSatisfy({ ($0.body + ($0.notes ?? [])).allSatisfy { $0.level <= 8 } }) else {
            throw ExporterError.serializationFailed("PPTX supports at most nine native list levels")
        }
        return try Self.package(slides, result: result)
    }

    static func package(_ slides: [Slide], result: ConverterResult, master: OfficeMaster? = nil) throws -> Data {
        let styled = slides.first?.canvas
        let count = max(slides.count, 1)
        let effectiveSlides = slides.isEmpty ? [Slide(title: "", body: [])] : slides
        let noteSlideIDs = Set(effectiveSlides.indices.filter { effectiveSlides[$0].notes != nil }.map { $0 + 1 })
        let packageBudget = PackageBudget()
        try packageBudget.admitStructure(slides: count, noteSlideIDs: noteSlideIDs)

        let headings = effectiveSlides.enumerated().flatMap { index, slide in
            let titles = (slide.title.isEmpty ? [] : [slide.title]) + slide.body.filter(\.isHeading).map(\.text)
            return titles.map { (title: $0, slide: index + 1) }
        }
        let fragments = MarkdownHeadingAnchors.slugs(headings.map(\.title))
        let fragmentSlides = Dictionary(uniqueKeysWithValues: zip(fragments, headings.map(\.slide)))
        var pkg = try OOXMLPackageWriter()
        try pkg.addCoreProperties(result, maximumBytes: 1024 * 1024)
        func addXML(_ path: String, _ xml: String) throws {
            try packageBudget.admitXML(path, xml)
            try pkg.addXML(path, xml)
        }
        let hasNotes = !noteSlideIDs.isEmpty
        var written = Set<String>()
        let defaults = styled == nil ? "" : #"<Default Extension="png" ContentType="image/png"/><Default Extension="jpeg" ContentType="image/jpeg"/>"#
        var types = Self.contentTypes(slideCount: count, noteSlideIDs: noteSlideIDs, defaults: defaults)

        try addXML("_rels/.rels", OOXMLPackageWriter.withCoreRelationship(Self.rootRels))
        try addXML("ppt/presentation.xml", Self.presentationXML(slideCount: count, notesMaster: hasNotes, wide: styled != nil))
        try addXML("ppt/_rels/presentation.xml.rels", Self.presentationRels(slideCount: count, notesMaster: hasNotes))
        try addXML("ppt/slideMasters/slideMaster1.xml", master?.xml ?? PPTXTemplates.slideMaster)
        try addXML("ppt/slideMasters/_rels/slideMaster1.xml.rels", master?.relationships ?? PPTXTemplates.slideMasterRels)
        if let master, let styled {
            if master.template {
                types = types.replacingOccurrences(of: "presentationml.presentation.main+xml", with: "presentationml.template.main+xml")
            }
            if let logo = master.logo {
                try packageBudget.reserveRelationship(id: "logo", suffix: "image", target: "../media/" + logo.name)
                try pkg.addData("ppt/media/" + logo.name, logo.asset.data)
                written.insert(logo.name)
            }
            for variant in OfficeMaster.Layout.allCases {
                let n = variant.rawValue
                let path = "ppt/slideLayouts/slideLayout\(n).xml"
                if n > 1 {
                    try packageBudget.reserveRelationship(id: "layout\(n)", suffix: "slideLayout", target: "../slideLayouts/slideLayout\(n).xml")
                    try packageBudget.reserveRelationship(id: "rId1", suffix: "slideMaster", target: "../slideMasters/slideMaster1.xml")
                    let declaration = #"<Override PartName="/\#(path)" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/>"#
                    types = types.replacingOccurrences(of: "</Types>", with: declaration + "</Types>")
                }
                try addXML(path, variant.xml(theme: styled.theme))
                try addXML("ppt/slideLayouts/_rels/slideLayout\(n).xml.rels", PPTXTemplates.slideLayoutRels)
            }
        } else {
            try addXML("ppt/slideLayouts/slideLayout1.xml", PPTXTemplates.slideLayout)
            try addXML("ppt/slideLayouts/_rels/slideLayout1.xml.rels", PPTXTemplates.slideLayoutRels)
        }
        try addXML("ppt/theme/theme1.xml", styled?.officeTheme ?? PPTXTemplates.theme)
        if hasNotes {
            // PowerPoint expects a notes master whenever notes slides exist.
            try addXML("ppt/notesMasters/notesMaster1.xml", PPTXTemplates.notesMaster)
            try addXML("ppt/notesMasters/_rels/notesMaster1.xml.rels", PPTXTemplates.notesMasterRels)
            try addXML("ppt/theme/theme2.xml", styled?.officeTheme ?? PPTXTemplates.theme)
        }
        for (i, slide) in effectiveSlides.enumerated() {
            try Task.checkCancellation()
            let layout = master?.layouts[i]
            var relationships = SlideRelationships(packageBudget: packageBudget)
            try addXML("ppt/slides/slide\(i + 1).xml", try slide.canvas?.xml(layout: layout, inheritBackground: master?.inheritBackground[i] == true) ?? Self.slideXML(slide, fragmentSlides: fragmentSlides, relationships: &relationships))
            var extraRels = relationships.xml
            for (index, item) in (slide.canvas?.items ?? []).enumerated() {
                if case let .chart(_, plot) = item {
                    extraRels += try plot.install(in: &pkg, types: &types, number: i + 1)
                }
                guard case let .picture(media, _) = item else { continue }
                if written.insert(media.name).inserted {
                    try pkg.addData("ppt/media/\(media.name)", media.asset.data)
                }
                let target = "../media/" + media.name
                let link = Authoring.Canvas.pictureLink(index)
                try packageBudget.reserveRelationship(id: link, suffix: "image", target: target)
                extraRels += #"<Relationship Id="\#(link)" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="\#(target)"/>"#
            }
            if let notes = slide.notes {
                var noteRelationships = SlideRelationships(packageBudget: packageBudget, notes: true)
                let number = i + 1
                try addXML("ppt/notesSlides/notesSlide\(number).xml", try Self.notesXML(notes, fragmentSlides: fragmentSlides, relationships: &noteRelationships))
                let backlink = "<Relationship Id=\"slide\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"../slides/slide\(number).xml\"/>"
                let master = "<Relationship Id=\"notesMaster\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesMaster\" Target=\"../notesMasters/notesMaster1.xml\"/>"
                let noteRels = OOXMLPackageWriter.xmlDeclaration + "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" + backlink + master + noteRelationships.xml + "</Relationships>"
                try addXML("ppt/notesSlides/_rels/notesSlide\(number).xml.rels", noteRels)
                extraRels += "<Relationship Id=\"notes\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesSlide\" Target=\"../notesSlides/notesSlide\(number).xml\"/>"
            }
            let rels = PPTXTemplates.slideRels.replacingOccurrences(of: "slideLayout1.xml", with: "slideLayout\(layout?.rawValue ?? 1).xml").replacingOccurrences(of: "</Relationships>", with: extraRels + "</Relationships>")
            try addXML("ppt/slides/_rels/slide\(i + 1).xml.rels", rels)
        }
        try addXML("[Content_Types].xml", OOXMLPackageWriter.withCoreContentType(types))
        return try pkg.data()
    }

    /// Matches the reader's package-wide part and relationship envelopes.
    /// Structural graph reservations precede any package serialization; links
    /// share this counter across every slide and notes part.
    final class PackageBudget {
        private let maximumParts: Int
        private var relationships: Int
        private var bytes: Int
        private let xmlBudget: PowerPointXML.Budget
        init(maximumParts: Int = 16_384, maximumRelationships: Int = 65_536, maximumBytes: Int = 16 * 1024 * 1024, xmlBudget: PowerPointXML.Budget = .init()) {
            self.xmlBudget = xmlBudget
            self.maximumParts = maximumParts; relationships = maximumRelationships; bytes = maximumBytes
        }
        /// Use the reader's SAX admission on actual generated XML before ZIP
        /// retention. Slides/notes and their cached layout/master/theme share the
        /// same allowance; manifests and relationship XML have independent parses.
        func admitXML(_ path: String, _ xml: String) throws {
            try Task.checkCancellation()
            let shared = !path.contains("/_rels/") && ["ppt/slides/", "ppt/notesSlides/", "ppt/slideLayouts/", "ppt/slideMasters/", "ppt/notesMasters/", "ppt/theme/"].contains { path.hasPrefix($0) }
            let allowance = shared ? xmlBudget : (path == "[Content_Types].xml" ? .init(nodes: 16_385, attributes: 32_768, bytes: 8 * 1024 * 1024) : .init())
            guard PowerPointXML.normalize(Data(xml.utf8), budget: allowance) != nil else {
                try Task.checkCancellation()
                throw ExporterError.serializationFailed("PPTX XML exceeds the reader's supported envelope: \(path)")
            }
        }
        func admitStructure(slides: Int, noteSlideIDs: Set<Int>) throws {
            // Ten fixed parts, plus the notes master, its relationships and its theme.
            let fixedParts = noteSlideIDs.isEmpty ? 10 : 13
            guard slides > 0, maximumParts >= fixedParts, slides <= (maximumParts - fixedParts) / 2,
                  noteSlideIDs.count <= (maximumParts - fixedParts - slides * 2) / 2,
                  noteSlideIDs.allSatisfy({ (1...slides).contains($0) }) else {
                throw ExporterError.serializationFailed("PPTX parts exceed the reader's package-entry limit")
            }
            for part in ["", "ppt/presentation.xml", "ppt/slideMasters/slideMaster1.xml", "ppt/slideLayouts/slideLayout1.xml", "ppt/theme/theme1.xml"] { try reserveMap(part) }
            try reserveRelationship(id: "rId1", suffix: "officeDocument", target: "ppt/presentation.xml")
            try reserveRelationship(id: "coreProperties", suffix: "metadata/core-properties", target: "docProps/core.xml", packageType: true)
            try reserveRelationship(id: "rId1", suffix: "slideMaster", target: "slideMasters/slideMaster1.xml")
            try reserveRelationship(id: "rId1", suffix: "slideLayout", target: "../slideLayouts/slideLayout1.xml")
            try reserveRelationship(id: "rId2", suffix: "theme", target: "../theme/theme1.xml")
            try reserveRelationship(id: "rId1", suffix: "slideMaster", target: "../slideMasters/slideMaster1.xml")
            if !noteSlideIDs.isEmpty {
                for part in ["ppt/notesMasters/notesMaster1.xml", "ppt/theme/theme2.xml"] { try reserveMap(part) }
                try reserveRelationship(id: "notesMaster", suffix: "notesMaster", target: "notesMasters/notesMaster1.xml")
                try reserveRelationship(id: "rId1", suffix: "theme", target: "../theme/theme2.xml")
            }
            for number in 1...slides {
                try Task.checkCancellation()
                try reserveMap("ppt/slides/slide\(number).xml")
                try reserveRelationship(id: "rId\(number + 1)", suffix: "slide", target: "slides/slide\(number).xml")
                try reserveRelationship(id: "rId1", suffix: "slideLayout", target: "../slideLayouts/slideLayout1.xml")
                if noteSlideIDs.contains(number) {
                    try reserveMap("ppt/notesSlides/notesSlide\(number).xml")
                    try reserveRelationship(id: "notes", suffix: "notesSlide", target: "../notesSlides/notesSlide\(number).xml")
                    try reserveRelationship(id: "slide", suffix: "slide", target: "../slides/slide\(number).xml")
                    try reserveRelationship(id: "notesMaster", suffix: "notesMaster", target: "../notesMasters/notesMaster1.xml")
                }
            }
        }
        private func reserveMap(_ part: String) throws { try reserveBytes(part.utf8.count + 64) }
        private func reserveBytes(_ count: Int) throws {
            guard count <= bytes else { throw ExporterError.serializationFailed("PPTX relationship storage exceeds the reader's aggregate limit") }
            bytes -= count
        }
        func reserveRelationship(id: String, suffix: String, target: String, packageType: Bool = false) throws {
            guard relationships > 0 else { throw ExporterError.serializationFailed("PPTX relationships exceed the reader's aggregate limit") }
            let prefix = packageType ? "http://schemas.openxmlformats.org/package/2006/relationships/" : "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
            try reserveBytes(id.utf8.count + prefix.utf8.count + suffix.utf8.count + target.utf8.count + 96)
            relationships -= 1
        }
    }

    struct SlideRelationships {
        private var identifiers: [String: String] = [:]
        private(set) var xml = ""
        private var remainingBytes: Int
        private let packageBudget: PackageBudget
        private let notes: Bool
        init(maximumBytes: Int = 8 * 1024 * 1024, packageBudget: PackageBudget = PackageBudget(), notes: Bool = false) {
            self.notes = notes
            self.packageBudget = packageBudget
            remainingBytes = max(0, maximumBytes - 1024) // package wrapper/layout relationship
        }
        func slideTarget(_ number: Int) -> String { (notes ? "../slides/" : "") + "slide\(number).xml" }
        mutating func add(target: String, jump: Bool) throws -> String {
            guard target.utf8.count <= 32 * 1024 else {
                throw ExporterError.serializationFailed("PPTX relationship target exceeds the reader's 32 KiB limit")
            }
            let key = (jump ? "slide:" : "external:") + target
            if let id = identifiers[key] { return id }
            guard identifiers.count < 65_536, target.utf8.count <= remainingBytes / 6 else {
                throw ExporterError.serializationFailed("Slide relationships exceed the supported budget")
            }
            let id = "hyperlink\(identifiers.count + 1)"
            // Notes retain one implicit slide backlink. Explicit jumps use the
            // permitted internal hyperlink relationship instead of another backlink.
            let type = jump && !notes ? "slide" : "hyperlink"
            let mode = jump ? "" : " TargetMode=\"External\""
            try packageBudget.reserveRelationship(id: id, suffix: type, target: target)
            let fragment = "<Relationship Id=\"\(id)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/\(type)\" Target=\"\(OOXMLPackageWriter.escapeAttribute(target))\"\(mode)/>"
            guard fragment.utf8.count <= remainingBytes else {
                throw ExporterError.serializationFailed("Slide relationships exceed the supported budget")
            }
            remainingBytes -= fragment.utf8.count
            identifiers[key] = id
            xml.append(contentsOf: fragment)
            return id
        }
    }

    // MARK: - Slide model

    struct Paragraph {
        let text: String
        var ordered: Bool? = nil
        var number: Int = 1
        var level: Int = 0
        var inlines: [MarkdownInline]? = nil
        var headingLevel: Int?
        var isHeading: Bool { headingLevel != nil }
        var listContinuation = false

        init(text: String, ordered: Bool? = nil, number: Int = 1, level: Int = 0, inlines: [MarkdownInline]? = nil) {
            self.text = text; self.ordered = ordered; self.number = number; self.level = level; self.inlines = inlines
        }
        init(markdown: String, ordered: Bool? = nil, number: Int = 1, level: Int = 0, normalizeLineBreaks: Bool = false) throws {
            try Task.checkCancellation()
            let parsed = MarkdownInlineParser.parse(markdown)
            try Task.checkCancellation()
            let nodes = normalizeLineBreaks ? try normalizedBreaks(parsed) : parsed
            self.init(text: nodes.plainText, ordered: ordered, number: number, level: level, inlines: nodes)
        }
    }
    struct Slide { let title: String; let body: [Paragraph]; var titleInlines: [MarkdownInline]? = nil; var notes: [Paragraph]? = nil; var canvas: Authoring.Canvas? = nil }

    static func slides(from result: ConverterResult, splitOnRules: Bool = false) throws -> [Slide] {
        // Preserve associated tables, including slides containing only tables.
        let explicit = result.sections.filter { $0.kind == .slide || ($0.slideNumber != nil && $0.kind != .image) }
        if !explicit.isEmpty {
            var numbered: [Int: [DocumentSection]] = [:]
            var unnumberedSlides: [[DocumentSection]] = []
            for section in explicit {
                try Task.checkCancellation()
                if let number = section.slideNumber, number > 0 {
                    guard number <= 10_000 else { throw ExporterError.serializationFailed("Slide provenance exceeds the supported deck size") }
                    numbered[number, default: []].append(section)
                } else { unnumberedSlides.append([section]) }
            }
            let maximum = numbered.keys.max() ?? 0
            var groups = maximum > 0 ? (1...maximum).map { numbered[$0] ?? [] } : []
            if !unnumberedSlides.isEmpty {
                groups = []
                var emitted: Set<Int> = []
                let orderedNumbers = numbered.keys.sorted()
                var numberedIndex = 0
                var nextGap = 1
                for section in explicit {
                    try Task.checkCancellation()
                    if let number = section.slideNumber, number > 0 {
                        guard emitted.insert(number).inserted else { continue }
                        // Keep unnumbered section slots, but fill numbered slots
                        // in provenance order, with associated sections together.
                        let orderedNumber = orderedNumbers[numberedIndex]
                        numberedIndex += 1
                        while nextGap < orderedNumber {
                            groups.append([])
                            nextGap += 1
                        }
                        groups.append(numbered[orderedNumber] ?? [])
                        nextGap = orderedNumber + 1
                    } else { groups.append([section]) }
                }
            }
            // Keynote's recovery path may carry text without slide provenance.
            // Keep it as a leading slide rather than losing it when tables exist.
            let unnumbered = result.sections.filter { $0.slideNumber == nil && $0.kind != .slide && $0.kind != .image }
            if !unnumbered.isEmpty {
                if groups.first?.isEmpty == true { groups[0] = unnumbered }
                else { groups.insert(unnumbered, at: 0) }
            }
            guard groups.count <= 10_000 else { throw ExporterError.serializationFailed("Slide count exceeds the supported deck size") }
            return try groups.map { sections in
                try Task.checkCancellation()
                let title = sections.first(where: { $0.kind == .slide })?.title ?? ""
                var titleInlines: [MarkdownInline]?
                let body = try sections.flatMap { section in
                          try Task.checkCancellation()
                          var visible = section
                          if section.kind == .slide, let originalNotes = section.metadata["notes"] {
                              // Match the same XML-safe text already used for
                              // visible Markdown, including notes cleaned to empty.
                              let notes = OOXMLPackageWriter.xmlSafeText(originalNotes)
                              let suffix = "### Notes\n\n" + notes
                              if visible.markdown == suffix { visible.markdown = "" }
                              else if visible.markdown.hasSuffix("\n\n" + suffix) { visible.markdown.removeLast(suffix.count + 2) }
                          }
                          var blocks = OfficeDocumentBlocks.parse(ConverterResult(sections: [visible]), includeSlideTitles: false)
                          if section.kind == .slide, let title = section.title,
                             case .heading(_, let text)? = blocks.first,
                             MarkdownInlineParser.parse(text).plainText == title {
                              if titleInlines == nil { titleInlines = MarkdownInlineParser.parse(text) }
                              blocks.removeFirst()
                          }
                          return try bodyLines(blocks)
                      }
                let noteSections = sections.filter { $0.kind == .slide }.compactMap { section -> DocumentSection? in
                    guard let notes = section.metadata["notes"] else { return nil }
                    return DocumentSection(markdown: OOXMLPackageWriter.xmlSafeText(notes), metadata: ["preservedWhitespace": section.metadata["preservedWhitespace"] ?? "0"])
                }
                let notes = noteSections.isEmpty ? nil : try bodyLines(OfficeDocumentBlocks.parse(ConverterResult(sections: noteSections), includeSlideTitles: false))
                return Slide(title: title, body: body, titleInlines: titleInlines, notes: notes)
            }
        }

        // Otherwise segment the merged Markdown at top-level headings.
        var slides: [Slide] = []
        var title = ""
        var titleInlines: [MarkdownInline]?
        var body: [Paragraph] = []
        var started = false
        func flush() throws {
            if started {
                guard slides.count < 10_000 else { throw ExporterError.serializationFailed("Slide count exceeds the supported deck size") }
                slides.append(Slide(title: title, body: body, titleInlines: titleInlines))
            }
        }

        for block in OfficeDocumentBlocks.parse(result) {
            try Task.checkCancellation()
            if case .rule = block, splitOnRules {
                // Use parsed rules so code fences and table delimiters stay literal.
                try flush()
                title = ""
                titleInlines = nil
                body = []
                started = false
            } else if case .heading(let level, let text) = block, level <= 2 {
                try flush()
                // The title placeholder shows visible text, not Markdown syntax
                // (`# **Q4** results` -> "Q4 results"), matching the body lines.
                titleInlines = MarkdownInlineParser.parse(text)
                title = titleInlines?.plainText ?? ""
                body = []
                started = true
            } else {
                started = true
                body += try bodyLines([block])
            }
        }
        try flush()
        return slides
    }

    static func bodyLines(_ blocks: [MarkdownBlock]) throws -> [Paragraph] {
        var lines: [Paragraph] = []
        for block in blocks {
            try Task.checkCancellation()
            switch block {
            case .heading(let level, let text):
                var paragraph = try Paragraph(markdown: text)
                paragraph.headingLevel = level
                lines.append(paragraph)
            case .paragraph(let text):
                lines.append(try Paragraph(markdown: text, normalizeLineBreaks: true))
            case .list(let list):
                for item in list.paragraphs() {
                    var paragraph = try Paragraph(markdown: item.text, ordered: item.continuation ? nil : item.ordered, number: item.number ?? 1, level: item.level, normalizeLineBreaks: true)
                    paragraph.listContinuation = item.continuation
                    lines.append(paragraph)
                }
            case .code(let code):
                for line in code.components(separatedBy: "\n") { try Task.checkCancellation(); lines.append(Paragraph(text: line, inlines: [.code(line)])) }
            case .blockquote(let quoteLines):
                for segment in DocumentRenderer.quoteDisplaySegments(quoteLines) {
                    if segment.contains("\n") {
                        // A grouped equation is literal, but quoted lines remain
                        // separate PowerPoint paragraphs as before.
                        for line in segment.components(separatedBy: "\n") {
                            try Task.checkCancellation()
                            lines.append(Paragraph(text: line, inlines: [.code(line)]))
                        }
                    } else {
                        lines.append(try Paragraph(markdown: segment))
                    }
                }
            case .table(let rows):
                for row in rows {
                    try Task.checkCancellation()
                    var nodes: [MarkdownInline] = []
                    for (index, cell) in row.enumerated() {
                        try Task.checkCancellation()
                        if index > 0 { nodes.append(.text("\t")) }
                        nodes += MarkdownInlineParser.parse(cell, tableCell: true)
                    }
                    lines.append(Paragraph(text: nodes.plainText, inlines: try normalizedBreaks(nodes)))
                }
            case .rule:
                lines.append(Paragraph(text: "---"))
            }
        }
        return lines
    }

    private static func normalizedBreaks(_ nodes: [MarkdownInline]) throws -> [MarkdownInline] {
        var result: [MarkdownInline] = []
        var textBuffer = ""
        func flushText() {
            if !textBuffer.isEmpty { result.append(.text(textBuffer)); textBuffer = "" }
        }
        for node in nodes {
            try Task.checkCancellation()
            let normalized: MarkdownInline
            switch node {
            case .lineBreak(let hard): normalized = .text(hard ? "\n" : " ")
            case .strong(let children): normalized = .strong(try normalizedBreaks(children))
            case .emphasis(let children): normalized = .emphasis(try normalizedBreaks(children))
            case .link(let label, let destination): normalized = .link(label: try normalizedBreaks(label), destination: destination)
            default: normalized = node
            }
            if case .text(let text) = normalized { textBuffer.append(contentsOf: text) }
            else { flushText(); result.append(normalized) }
        }
        flushText()
        return result
    }

    // MARK: - Slide part

    private static func paragraphProvenance(_ paragraph: Paragraph) -> String {
        if let level = paragraph.headingLevel, (1...6).contains(level) {
            return "<a:extLst><a:ext uri=\"https://picomlx.github.io/picodocs/markdown/heading\"><pd:heading xmlns:pd=\"https://picomlx.github.io/picodocs/markdown\" level=\"\(level)\"/></a:ext></a:extLst>"
        }
        return paragraph.listContinuation ? "<a:extLst><a:ext uri=\"https://picomlx.github.io/picodocs/markdown/listContinuation\"><pd:listContinuation xmlns:pd=\"https://picomlx.github.io/picodocs/markdown\"/></a:ext></a:extLst>" : ""
    }

    static func slideXML(_ slide: Slide, fragmentSlides: [String: Int], relationships: inout SlideRelationships) throws -> String {
        try Task.checkCancellation()
        let titleRuns = "<a:p>\(try runs(slide.titleInlines ?? [.text(slide.title)], fragmentSlides: fragmentSlides, relationships: &relationships))</a:p>"
        let bodyParagraphs: String
        if slide.body.isEmpty {
            bodyParagraphs = "<a:p/>"
        } else {
            bodyParagraphs = try slide.body.map { paragraph in
                try Task.checkCancellation()
                let properties: String
                var nodes = paragraph.inlines ?? [.text(paragraph.text)]
                switch paragraph.ordered {
                case true? where !(1...32767).contains(paragraph.number):
                    properties = "<a:pPr lvl=\"\(min(paragraph.level, 8))\"><a:buNone/></a:pPr>"
                    nodes.insert(.text("\(paragraph.number). "), at: 0)
                case true?: properties = "<a:pPr lvl=\"\(min(paragraph.level, 8))\"><a:buAutoNum type=\"arabicPeriod\" startAt=\"\(paragraph.number)\"/></a:pPr>"
                case false?: properties = "<a:pPr lvl=\"\(min(paragraph.level, 8))\"><a:buChar char=\"•\"/></a:pPr>"
                case nil:
                    let provenance = paragraphProvenance(paragraph)
                    properties = "<a:pPr lvl=\"\(min(paragraph.level, 8))\"><a:buNone/>\(provenance)</a:pPr>"
                }
                let runs = try runs(nodes, fragmentSlides: fragmentSlides, relationships: &relationships)
                return "<a:p>\(properties)\(runs)</a:p>"
            }.joined()
        }
        return OOXMLPackageWriter.xmlDeclaration + """
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
        xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <p:cSld><p:spTree>\
        <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>\
        <p:grpSpPr/>\
        <p:sp><p:nvSpPr><p:cNvPr id="2" name="Title 1"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr>\
        <p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr>\
        <p:spPr><a:xfrm><a:off x="685800" y="457200"/><a:ext cx="7772400" cy="1143000"/></a:xfrm>\
        <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>\
        <p:txBody><a:bodyPr/><a:lstStyle/>\(titleRuns)</p:txBody></p:sp>\
        <p:sp><p:nvSpPr><p:cNvPr id="3" name="Content 2"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr>\
        <p:nvPr><p:ph type="body" idx="1"/></p:nvPr></p:nvSpPr>\
        <p:spPr><a:xfrm><a:off x="685800" y="1600200"/><a:ext cx="7772400" cy="4525963"/></a:xfrm>\
        <a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>\
        <p:txBody><a:bodyPr/><a:lstStyle/>\(bodyParagraphs)</p:txBody></p:sp>\
        </p:spTree></p:cSld><p:clrMapOvr><a:overrideClrMapping bg1="lt1" tx1="dk1" bg2="lt2" tx2="dk2" \
        accent1="accent1" accent2="accent2" accent3="accent3" accent4="accent4" accent5="accent5" \
        accent6="accent6" hlink="hlink" folHlink="folHlink"/></p:clrMapOvr></p:sld>
        """
    }

    /// Hyperlinks belong to runs and reference this slide's relationship part.
    private static func runs(_ nodes: [MarkdownInline], bold: Bool = false, italic: Bool = false, link: (id: String, jump: Bool, fragment: String?)? = nil, fragmentSlides: [String: Int], relationships: inout SlideRelationships) throws -> String {
        var output = ""
        for node in nodes {
            try Task.checkCancellation()
            switch node {
            case .strong(let children):
                output += try runs(children, bold: true, italic: italic, link: link, fragmentSlides: fragmentSlides, relationships: &relationships)
            case .emphasis(let children):
                output += try runs(children, bold: bold, italic: true, link: link, fragmentSlides: fragmentSlides, relationships: &relationships)
            case .link(let label, let destination):
                guard !destination.isEmpty, DocumentRenderer.isSafeURL(destination, isImage: false) else {
                    output += try runs(label, bold: bold, italic: italic, fragmentSlides: fragmentSlides, relationships: &relationships)
                    continue
                }
                let id: String
                let jump: Bool
                if destination.hasPrefix("#") {
                    let fragment = String(destination.dropFirst())
                    guard let targetSlide = fragmentSlides[fragment.removingPercentEncoding ?? fragment] else {
                        output += try runs(label, bold: bold, italic: italic, fragmentSlides: fragmentSlides, relationships: &relationships)
                        continue
                    }
                    id = try relationships.add(target: relationships.slideTarget(targetSlide), jump: true)
                    jump = true
                } else {
                    id = try relationships.add(target: OOXMLPackageWriter.relationshipURI(destination), jump: false)
                    jump = false
                }
                output += try runs(label, bold: bold, italic: italic, link: (id, jump, jump ? destination : nil), fragmentSlides: fragmentSlides, relationships: &relationships)
            default:
                let text = [node].plainText
                var attributes = bold ? " b=\"1\"" : ""
                if italic { attributes += " i=\"1\"" }
                let font: String
                if case .code = node { font = "<a:latin typeface=\"Courier New\"/>" } else { font = "" }
                let hyperlink = link.map { link in
                    let provenance = link.fragment.map { "<a:extLst><a:ext uri=\"https://picomlx.github.io/picodocs/markdown/slideFragment\"><pd:slideFragment xmlns:pd=\"https://picomlx.github.io/picodocs/markdown\" val=\"\(OOXMLPackageWriter.escapeAttribute($0))\"/></a:ext></a:extLst>" } ?? ""
                    return "<a:hlinkClick r:id=\"\(link.id)\"\(link.jump ? " action=\"ppaction://hlinksldjump\"" : "")>\(provenance)</a:hlinkClick>"
                } ?? ""
                let properties = attributes.isEmpty && hyperlink.isEmpty && font.isEmpty ? "" : "<a:rPr\(attributes)>\(font)\(hyperlink)</a:rPr>"
                output += try text.components(separatedBy: "\n").map { line in
                    try Task.checkCancellation()
                    return "<a:r>\(properties)<a:t\(line.first?.isWhitespace == true || line.last?.isWhitespace == true ? " xml:space=\"preserve\"" : "")>\(OOXMLPackageWriter.escape(line))</a:t></a:r>"
                }.joined(separator: "<a:br/>")
            }
        }
        return output
    }

    /// Native presenter notes live in a notes-slide part with a backlink to the
    /// owning slide. External hyperlinks/styles use the same run writer as slides.
    static func notesXML(_ paragraphs: [Paragraph], fragmentSlides: [String: Int], relationships: inout SlideRelationships) throws -> String {
        var body = ""
        for paragraph in paragraphs {
            try Task.checkCancellation()
            let properties: String
            if paragraph.ordered == true, (1...32767).contains(paragraph.number) {
                properties = "<a:pPr lvl=\"\(min(paragraph.level, 8))\"><a:buAutoNum type=\"arabicPeriod\" startAt=\"\(paragraph.number)\"/></a:pPr>"
            } else if paragraph.ordered == false {
                properties = "<a:pPr lvl=\"\(min(paragraph.level, 8))\"><a:buChar char=\"•\"/></a:pPr>"
            } else {
                let provenance = paragraphProvenance(paragraph)
                properties = "<a:pPr lvl=\"\(min(paragraph.level, 8))\"><a:buNone/>" + provenance + "</a:pPr>"
            }
            var nodes = paragraph.inlines ?? [.text(paragraph.text)]
            if paragraph.ordered == true, !(1...32767).contains(paragraph.number) { nodes.insert(.text("\(paragraph.number). "), at: 0) }
            body += "<a:p>" + properties + (try runs(nodes, fragmentSlides: fragmentSlides, relationships: &relationships)) + "</a:p>"
        }
        if body.isEmpty { body = "<a:p/>" }
        return OOXMLPackageWriter.xmlDeclaration + """
        <p:notes xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><p:cSld><p:spTree>        <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>        <p:sp><p:nvSpPr><p:cNvPr id="2" name="Notes"/><p:cNvSpPr/><p:nvPr><p:ph type="body"/></p:nvPr></p:nvSpPr><p:spPr/>        <p:txBody><a:bodyPr/><a:lstStyle/>\(body)</p:txBody></p:sp></p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:notes>
        """
    }

    // MARK: - Package parts (dynamic)

    private static let rootRels = OOXMLPackageWriter.xmlDeclaration + """
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
    <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>\
    </Relationships>
    """

    private static func contentTypes(slideCount: Int, noteSlideIDs: Set<Int>, defaults: String) -> String {
        var overrides = """
        <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>\
        <Override PartName="/ppt/slideMasters/slideMaster1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml"/>\
        <Override PartName="/ppt/slideLayouts/slideLayout1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml"/>\
        <Override PartName="/ppt/theme/theme1.xml" ContentType="application/vnd.openxmlformats-officedocument.theme+xml"/>
        """
        if !noteSlideIDs.isEmpty {
            overrides += "<Override PartName=\"/ppt/notesMasters/notesMaster1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.notesMaster+xml\"/>"
            overrides += "<Override PartName=\"/ppt/theme/theme2.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.theme+xml\"/>"
        }
        for i in 1...slideCount {
            overrides += "<Override PartName=\"/ppt/slides/slide\(i).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>"
        }
        for number in noteSlideIDs.sorted() {
            overrides += "<Override PartName=\"/ppt/notesSlides/notesSlide\(number).xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml\"/>"
        }
        return OOXMLPackageWriter.xmlDeclaration + """
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\(defaults)\(overrides)</Types>
        """
    }

    private static func presentationXML(slideCount: Int, notesMaster: Bool, wide: Bool = false) -> String {
        // sldMasterIdLst uses rId1; slides use rId2... (see presentationRels).
        // The notes master list must follow sldMasterIdLst and precede sldIdLst.
        let notesMasters = notesMaster ? "<p:notesMasterIdLst><p:notesMasterId r:id=\"notesMaster\"/></p:notesMasterIdLst>" : ""
        var sldIds = ""
        for i in 1...slideCount {
            sldIds += "<p:sldId id=\"\(255 + i)\" r:id=\"rId\(i + 1)\"/>"
        }
        return OOXMLPackageWriter.xmlDeclaration + """
        <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" \
        xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" \
        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <p:sldMasterIdLst><p:sldMasterId id="2147483648" r:id="rId1"/></p:sldMasterIdLst>\(notesMasters)\
        <p:sldIdLst>\(sldIds)</p:sldIdLst>\
        \(wide ? #"<p:sldSz cx="12192000" cy="6858000" type="screen16x9"/>"# : #"<p:sldSz cx="9144000" cy="6858000" type="screen4x3"/>"#)\
        <p:notesSz cx="6858000" cy="9144000"/></p:presentation>
        """
    }

    private static func presentationRels(slideCount: Int, notesMaster: Bool) -> String {
        var rels = "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster\" Target=\"slideMasters/slideMaster1.xml\"/>"
        if notesMaster {
            rels += "<Relationship Id=\"notesMaster\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesMaster\" Target=\"notesMasters/notesMaster1.xml\"/>"
        }
        for i in 1...slideCount {
            rels += "<Relationship Id=\"rId\(i + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide\(i).xml\"/>"
        }
        return OOXMLPackageWriter.xmlDeclaration + """
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\(rels)</Relationships>
        """
    }
}
