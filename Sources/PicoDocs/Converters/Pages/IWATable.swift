//
//  IWATable.swift
//  PicoDocs
//
//  Reconstructs Apple iWork (Pages/Numbers/Keynote) tables from decompressed IWA
//  object streams into GitHub-flavored Markdown grid tables, and (via
//  `inlineBlocks`) renders the Pages body as paragraphs with Markdown headings,
//  bullet/numbered lists, inline bold/italic emphasis, and hyperlinks,
//  interleaving each table at its attachment point.
//
//  A table is assembled from three object kinds, joined through the document
//  object graph (`MessageInfo.object_references`):
//
//    • TST.TableModelArchive (type 6001 / 6316) — the table itself; its
//      references point at one or more Tiles and the DataLists backing its
//      columns (one per aspect: strings, formats, styles, …).
//    • TST.Tile (type 6002) — the cell grid: `repeated TileRowInfo` (field 5),
//      each row carrying a packed cell buffer (field 6) and a uint16 offset
//      array (field 7). A cell record begins `05 <value-type>`; the value-type
//      byte selects how to read offset +12: rich text key (0x09), inline text
//      key (0x03), or a date as a double in seconds since 2001-01-01 (0x05).
//    • TST.DataList (type 6005) — the cell-value store, two flavors keyed by
//      `list_type` (field 1): rich text (`8`) maps a key (entry field 1) to a
//      RichTextPayload (entry field 9 → 6218 → 2001 TSWP.StorageArchive); inline
//      text (`1`) stores the string directly in the entry (field 3, Keynote).
//
//  Confirmed against real `.pages` and `.key` fixtures (text + date cells).
//
//  Scope: text, date/time, Boolean, number, and formula-result/error cells; duration cells aren't
//  decoded yet and render empty. For Pages, tables are placed inline at their
//  attachment point (see PagesConverter); for Keynote, with the slide that owns
//  them (see KeynoteConverter).
//

import Foundation

enum IWATable {

    private static let tableInfoType: UInt64 = 6000
    private static let tileType: UInt64 = 6002
    private static let dataListType: UInt64 = 6005
    private static let stringListType: UInt64 = 8       // DataList.list_type for strings
    private static let richTextPayloadType: UInt64 = 6218
    private static let storageType: UInt64 = 2001
    private static let hyperlinkFieldType: UInt64 = 2032   // TSWP.HyperlinkFieldArchive (smart field)
    private static let tableModelTypes: Set<UInt64> = [6001, 6316]   // TST.TableModelArchive
    private static let inlineListType: UInt64 = 1        // DataList.list_type for inline cell text
    private static let formatListType: UInt64 = 2        // DataList.list_type for number formats
    // Cell record value-type byte (record offset 1) selects how to read offset
    // +12: rich text key (f1==8 list), inline text key (f1==1 list), a date
    // (double, seconds since 2001-01-01), or a number / currency value (IEEE-754
    // decimal128), including formula results. Duration cells aren't decoded yet.
    private static let richTextCell: UInt8 = 0x09
    private static let inlineTextCell: UInt8 = 0x03
    private static let dateCell: UInt8 = 0x05
    private static let booleanCell: UInt8 = 0x06
    private static let errorCell: UInt8 = 0x08
    private static let numberCell: UInt8 = 0x02
    private static let currencyCell: UInt8 = 0x0a

    /// One ordered piece of a converted body — a run of text or a reconstructed
    /// table, in reading order. Text is raw; the caller normalizes it.
    enum Block: Equatable {
        case text(String)
        case table(String)
    }

    struct PreparedDocument {
        let objects: [UInt64: IWAArchive.Object]
        let bodyObjects: [IWAArchive.Object]
        let streamObjects: [[IWAArchive.Object]]
        let tableMarkdown: [UInt64: String]
        init(documentStream: [UInt8]?, streams: [[UInt8]], objectBudget: IWAObjectBudget, outputBudget: IWAOutputBudget? = nil, preserveCellWhitespace: Bool = false) throws {
            guard objectBudget.reserve(streams.count * 32) else { try objectBudget.check(); throw PicoDocsError.fileCorrupted }
            let documentIndex = documentStream.flatMap { streams.firstIndex(of: $0) }
            var streamObjects = Array(repeating: [IWAArchive.Object](), count: streams.count)
            var bodyObjects: [IWAArchive.Object] = []
            objects = buildObjects(streams, objectBudget: objectBudget) { index, decoded in
                streamObjects[index] = decoded
                if index == documentIndex { bodyObjects = decoded }
            }
            try objectBudget.check()
            self.bodyObjects = bodyObjects
            self.streamObjects = streamObjects
            tableMarkdown = reconstructTables(objects, budget: outputBudget, objectBudget: objectBudget, preserveCellWhitespace: preserveCellWhitespace)
            try objectBudget.check()
        }
    }

    /// Every text table across the given decompressed IWA streams, rendered as
    /// Markdown and ordered by tile identifier (a stable proxy for document
    /// order). This is the appended-table fallback; `inlineBlocks` instead places
    /// tables at their attachment points. Best-effort: a document with no tables
    /// yields `[]`.
    static func markdownTables(from streams: [[UInt8]], objectBudget: IWAObjectBudget? = nil, prepared: PreparedDocument? = nil) -> [String] {
        let parseBudget = objectBudget ?? IWAObjectBudget()
        let byTile = prepared?.tableMarkdown ?? reconstructTables(buildObjects(streams, objectBudget: parseBudget), objectBudget: parseBudget)
        return byTile.keys.sorted().compactMap { byTile[$0] }
    }

    /// Reconstructed tables grouped by the slide that owns them: a table's tile
    /// must be reachable from that slide object, without descending into the
    /// master/template subgraphs in `blocked` (a real slide references its
    /// template directly, so otherwise its placeholder tables — which live in
    /// shared streams, not master-named components — would be pulled in). A tile is
    /// attributed to the first slide, in the given order, that reaches it. Lets
    /// Keynote place each table with its slide instead of appending all at the end.
    static func tablesBySlide(slideIDs: [UInt64], in streams: [[UInt8]],
                              excludingSubgraphs blocked: Set<UInt64>, objectBudget: IWAObjectBudget? = nil, prepared: PreparedDocument? = nil) -> [UInt64: [String]] {
        attributedTables(rootIDs: slideIDs, in: streams, excludingSubgraphs: blocked, objectBudget: objectBudget, prepared: prepared).byRoot
    }

    /// Preserve unclaimed tile identities as well as attributed ones. Identical
    /// rendered tables can belong to different physical table objects.
    static func attributedTables(rootIDs slideIDs: [UInt64], in streams: [[UInt8]],
                                 excludingSubgraphs blocked: Set<UInt64>, budget: IWAOutputBudget? = nil, objectBudget: IWAObjectBudget? = nil, drawableOrder: Bool = false, prepared: PreparedDocument? = nil) -> (byRoot: [UInt64: [String]], unclaimed: [String]) {
        let parseBudget = objectBudget ?? IWAObjectBudget()
        let objects = prepared?.objects ?? buildObjects(streams, objectBudget: parseBudget)
        let tableMarkdown = prepared?.tableMarkdown ?? reconstructTables(objects, budget: budget, objectBudget: parseBudget)
        guard !Task.isCancelled, budget?.active != false, !tableMarkdown.isEmpty else { return ([:], []) }
        let tiles = Set(tableMarkdown.keys)

        var result: [UInt64: [String]] = [:]
        var claimed = Set<UInt64>()
        for slideID in slideIDs {
            if claimed.count == tiles.count { break }
            guard parseBudget.active, budget?.active != false else { return ([:], []) }
            var markdowns: [String] = []
            for tile in reachableTiles(from: slideID, objects: objects, tiles: tiles, blocked: blocked, objectBudget: parseBudget, drawableOrder: drawableOrder)
            where claimed.insert(tile).inserted {
                if let markdown = tableMarkdown[tile] { markdowns.append(markdown) }
            }
            guard parseBudget.active else { return ([:], []) }
            if !markdowns.isEmpty { result[slideID] = markdowns }
        }
        return (result, tableMarkdown.keys.sorted().filter { !claimed.contains($0) }.compactMap { tableMarkdown[$0] })
    }

    /// Walk each Numbers drawable's containment subtree before the next one.
    /// Other iWork callers retain breadth-first discovery. Both routes share a
    /// cumulative edge/node allowance across roots and admit queued work first.
    static func reachableTiles(from root: UInt64, objects: [UInt64: IWAArchive.Object],
                               tiles: Set<UInt64>, blocked: Set<UInt64>, objectBudget: IWAObjectBudget? = nil,
                               drawableOrder: Bool = false) -> [UInt64] {
        let work = objectBudget ?? IWAObjectBudget()
        var found: [UInt64] = [], foundIDs: Set<UInt64> = []
        if drawableOrder {
            var pending: [UInt64] = [root]
            var visited: Set<UInt64> = []
            while let id = pending.popLast() {
                guard work.reserveVisit() else { return [] }
                guard visited.insert(id).inserted else { continue }
                if tiles.contains(id), foundIDs.insert(id).inserted { found.append(id) }
                guard let object = objects[id] else { continue }
                let ordered = orderedDrawables(object, objectBudget: work)
                    ?? numbersTableReferences(object, objects: objects, tiles: tiles, objectBudget: work)
                for id in ordered.reversed() {
                    guard work.reserveVisit() else { return [] }
                    if !blocked.contains(id) { pending.append(id) }
                }
            }
        } else {
            var frontier = [root], visited: Set<UInt64> = [root]
            for _ in 0..<12 {
                var next: [UInt64] = []
                for id in frontier {
                    guard work.reserveVisit() else { return [] }
                    guard let object = objects[id] else { continue }
                    for reference in object.references {
                        guard work.reserveVisit() else { return [] }
                        if blocked.contains(reference) { continue }
                        if tiles.contains(reference), foundIDs.insert(reference).inserted { found.append(reference) }
                        if visited.insert(reference).inserted { next.append(reference) }
                    }
                }
                if next.isEmpty { break }
                frontier = next
            }
        }
        return work.active ? found : []
    }

    /// Some Numbers writers omit envelope references but retain the table links
    /// in the messages. Follow those links only when the envelope has none.
    private static func numbersTableReferences(_ object: IWAArchive.Object, objects: [UInt64: IWAArchive.Object],
                                               tiles: Set<UInt64>, objectBudget: IWAObjectBudget) -> [UInt64] {
        guard object.references.isEmpty else { return object.references }
        if object.type == tableInfoType,
           let modelID = reference(field: 2, in: object.payload, objectBudget: objectBudget),
           let model = objects[modelID], tableModelTypes.contains(model.type) {
            return [modelID]
        }
        if tableModelTypes.contains(object.type) {
            return tableTiles(object, available: tiles, objectBudget: objectBudget).map(\.id)
        }
        return []
    }

    private static func orderedDrawables(_ object: IWAArchive.Object, objectBudget: IWAObjectBudget) -> [UInt64]? {
        guard object.type == 2 || object.type == 3008 else { return nil } // TN.Sheet / TSD.Group
        var reader = ProtobufReader(object.payload, objectBudget: objectBudget), ids: [UInt64] = []
        var partial = false
        while let field = reader.next() {
            if field.number == 2 {
                guard case .length(let bytes) = field.value,
                      let id = referencedID(in: bytes, objectBudget: objectBudget) else { partial = true; continue }
                guard objectBudget.reserve(16) else { return [] }
                ids.append(id)
            }
        }
        // A partial native order must not hide still-valid envelope references.
        // The existing fallback uses that complete available order and the same
        // bounded DFS/visited identities as an undecodable drawable list.
        if partial || reader.malformed { return nil }
        return ids.isEmpty ? nil : ids
    }

    /// Splits the document body into ordered text/table blocks: body text is
    /// rendered paragraph-by-paragraph with Markdown headings (from each paragraph's
    /// ParagraphStyle) and inline emphasis/links (character styles and hyperlink
    /// smart fields), and each reconstructed table is placed inline at its ￼
    /// (U+FFFC) attachment position. Returns nil — so the caller can fall back to
    /// appended tables — only when the ￼ markers can't be matched 1:1 to attachment
    /// runs, so a table is never dropped. Offsets are UTF-16 code units, the index
    /// space iWork's run/attachment character indices use.
    static func inlineBlocks(documentStream: [UInt8], in streams: [[UInt8]], objectBudget: IWAObjectBudget? = nil, prepared: PreparedDocument? = nil) throws -> [Block]? {
        try Task.checkCancellation()
        let prepared = try prepared ?? PreparedDocument(documentStream: documentStream, streams: streams, objectBudget: objectBudget ?? IWAObjectBudget())
        let objects = prepared.objects
        let tableMarkdown = prepared.tableMarkdown
        try objectBudget?.check()
        try Task.checkCancellation()
        let tiles = Set(tableMarkdown.keys)

        var blocks: [Block] = []
        var placed = Set<UInt64>()
        // Body storages in document (stream) order; each carries its own text and
        // run tables (paragraph/character styles, smart fields) and attachments.
        for storage in prepared.bodyObjects where storage.type == storageType {
            try Task.checkCancellation()
            guard let body = bodyStorage(storage, objects: objects, inlineTableTiles: tiles) else { continue }   // kind 0 only
            let attachments = attachmentRuns(in: storage)
            let markers = body.units.indices.filter { body.units[$0] == 0xFFFC }
            guard markers.count == attachments.count else { return nil }    // can't map 1:1

            // Split the body only at table attachments; non-table markers (inline
            // images) stay in the text and are dropped during paragraph rendering,
            // so an image mid-paragraph doesn't break the paragraph into two blocks.
            // List numbering carries across the table splits, so an ordered list an
            // inline table interrupts keeps counting as it does without the split.
            // Each later segment opens with the rest of the paragraph the table sat
            // in, which was already numbered before the split.
            var segmentStart = 0
            var lists = ListState()
            var continuesParagraph = false
            for (marker, attachment) in zip(markers, attachments) {
                guard let tile = reachableTile(from: attachment.objectID, objects: objects, tiles: tiles),
                      let markdown = tableMarkdown[tile] else { continue }  // image: leave ￼ in the text
                let segment = try renderParagraphs(body, segmentStart ..< marker, objects: objects,
                                               lists: &lists, continuesParagraph: continuesParagraph, flushEmptyAtEnd: true)
                if !segment.isEmpty { blocks.append(.text(segment)) }
                let indent = lists.lastList == nil ? "" : String(repeating: " ", count: lists.markerWidth)
                blocks.append(.table(markdown.components(separatedBy: "\n").map { indent + $0 }.joined(separator: "\n")))
                lists.afterInlineTable = lists.lastList != nil
                placed.insert(tile)
                segmentStart = marker + 1                                   // drop the table ￼
                continuesParagraph = true
            }
            let tail = try renderParagraphs(body, segmentStart ..< body.units.count, objects: objects,
                                        lists: &lists, continuesParagraph: continuesParagraph)
            if !tail.isEmpty { blocks.append(.text(tail)) }
        }
        // Commit to inline layout only if every reconstructed table found a home.
        try Task.checkCancellation()
        return placed == tiles ? blocks : nil
    }

    /// The document body rendered as heading-aware Markdown *without* inline tables.
    /// Used by PagesConverter's fallback (when `inlineBlocks` bails on table
    /// placement) so styles still produce Markdown while the tables are appended
    /// separately; attachment marks are dropped. Empty when there is no body text,
    /// so the caller can degrade to plain extraction.
    static func bodyMarkdown(documentStream: [UInt8], in streams: [[UInt8]], objectBudget: IWAObjectBudget? = nil, prepared: PreparedDocument? = nil) throws -> String {
        let objects = prepared?.objects ?? buildObjects(streams, objectBudget: objectBudget)
        try objectBudget?.check()
        var parts: [String] = []
        for storage in prepared?.bodyObjects ?? IWAArchive.objects(in: documentStream, objectBudget: objectBudget) where storage.type == storageType {
            guard let body = bodyStorage(storage, objects: objects) else { continue }
            var lists = ListState()
            let rendered = try renderParagraphs(body, 0 ..< body.units.count, objects: objects,
                                            lists: &lists, continuesParagraph: false)
            if !rendered.isEmpty { parts.append(rendered) }
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: - Body storage

    /// One body storage prepared for rendering: its UTF-16 units plus the run tables
    /// it carries — paragraph styles (field 5 → headings), character styles (field 8
    /// → emphasis), smart fields (field 11 → hyperlinks), list styles (field 7 →
    /// bullets/numbers) and paragraph data (field 6 → explicit list restarts) — with
    /// character-style traits, link URLs and list markers pre-resolved so rendering
    /// needs no further object lookups.
    private struct BodyStorage {
        let units: [UInt16]
        let escapedBackslashes: (after: [Int], before: Set<Int>)
        let paragraphStyles: [(offset: Int, id: UInt64?)]
        let characterStyles: [(offset: Int, id: UInt64?)]
        let smartFields: [(offset: Int, id: UInt64?)]
        let listStyles: [(offset: Int, id: UInt64?)]
        let listRestarts: [(offset: Int, value: UInt64)]
        let traits: [UInt64: (bold: Bool, italic: Bool)]
        let links: [UInt64: String]
        let listMarkers: [UInt64: ListMarker]
    }

    /// Builds a `BodyStorage` for a kind-0 text storage, or nil for a header/footer
    /// (non-body) storage.
    private static func bodyStorage(_ storage: IWAArchive.Object,
                                    objects: [UInt64: IWAArchive.Object], inlineTableTiles: Set<UInt64> = []) -> BodyStorage? {
        guard let text = bodyStorageText(storage) else { return nil }       // kind 0 only
        let characterStyles = indexedReferences(in: storage, field: 8)
        let smartFields = indexedReferences(in: storage, field: 11)
        let listStyles = indexedReferences(in: storage, field: 7)
        let paragraphStyles = indexedReferences(in: storage, field: 5)
        var traits: [UInt64: (bold: Bool, italic: Bool)] = [:]
        for id in Set(characterStyles.compactMap(\.id)) { traits[id] = characterTraits(of: id, in: objects) }
        var links: [UInt64: String] = [:]
        for id in Set(smartFields.compactMap(\.id)) where objects[id]?.type == hyperlinkFieldType {
            if let url = hyperlinkURL(of: id, in: objects) { links[id] = url }
        }
        var listMarkers: [UInt64: ListMarker] = [:]
        var remainingStyleWork = 65_536
        for id in Set(listStyles.compactMap(\.id)).sorted() {
            guard remainingStyleWork > 0 else { break }
            if let marker = listMarker(of: id, in: objects, remainingWork: &remainingStyleWork) { listMarkers[id] = marker }
        }
        let units = Array(text.utf16)
        var tableOffsets: Set<Int> = []
        if !inlineTableTiles.isEmpty {
            let markers = units.indices.filter { units[$0] == 0xFFFC }
            let attachments = attachmentRuns(in: storage)
            if markers.count == attachments.count {
                for (marker, attachment) in zip(markers, attachments) {
                    if reachableTile(from: attachment.objectID, objects: objects, tiles: inlineTableTiles) != nil { tableOffsets.insert(marker) }
                }
            }
        }
        // Native list content receives escaped block starts and generated markers.
        // Use those same paragraph styles when deciding code/fence escape context.
        var nativeListParagraphs: [Range<Int>] = []
        var paragraphStart = 0
        for end in 0...units.count where end == units.count || isParagraphSeparator(units[end]) {
            let range = paragraphStart..<end
            let paragraphStyle = majorityStyle(units, paragraphStyles, range, total: units.count)
            let listStyle = majorityStyle(units, listStyles, range, total: units.count, includeUnstyled: true)
            if headingLevel(styleName(paragraphStyle, objects: objects)) == nil,
               let listStyle, listMarkers[listStyle] != nil { nativeListParagraphs.append(range) }
            paragraphStart = end + 1
        }
        return BodyStorage(units: units, escapedBackslashes: visibleEscapeProjection(text, boundaries: Set(characterStyles.map(\.offset) + smartFields.map(\.offset)), hardBoundaries: tableOffsets, nativeListParagraphs: nativeListParagraphs),
                           paragraphStyles: paragraphStyles,
                           characterStyles: characterStyles, smartFields: smartFields,
                           listStyles: listStyles, listRestarts: listRestarts(in: storage),
                           traits: traits, links: links, listMarkers: listMarkers)
    }

    /// Escape the rendered stream, then project insertions back to storage indices.
    private static func visibleEscapeProjection(_ text: String, boundaries: Set<Int>, hardBoundaries: Set<Int> = [], nativeListParagraphs: [Range<Int>] = []) -> (after: [Int], before: Set<Int>) {
        let units = Array(text.utf16)
        var offsets: [Int] = []
        for index in units.indices {
            if hardBoundaries.contains(index) || (units[index] != 0xFFFC && !isStrippedControl(units[index])) { offsets.append(index) }
        }
        // renderInline trims each paragraph/attachment fragment. Remove exactly
        // those edge units from escape context, retaining their original offsets.
        var trimmedOffsets: [Int] = [], start = 0
        func isWhitespace(_ offset: Int) -> Bool {
            UnicodeScalar(Int(units[offset])).map { CharacterSet.whitespacesAndNewlines.contains($0) } ?? false
        }
        func appendParagraph(_ range: Range<Int>) {
            var lower = range.lowerBound, upper = range.upperBound
            while lower < upper, isWhitespace(offsets[lower]) { lower += 1 }
            while upper > lower, isWhitespace(offsets[upper - 1]) { upper -= 1 }
            trimmedOffsets.append(contentsOf: offsets[lower..<upper])
        }
        for index in offsets.indices where hardBoundaries.contains(offsets[index]) || isParagraphSeparator(units[offsets[index]]) {
            appendParagraph(start..<index)
            trimmedOffsets.append(offsets[index]); start = index + 1
        }
        appendParagraph(start..<offsets.count)
        offsets = trimmedOffsets
        var visibleBoundaries: Set<Int> = [], visibleIndex = 0
        for index in units.indices {
            if boundaries.contains(index) { visibleBoundaries.insert(visibleIndex) }
            if visibleIndex < offsets.count, offsets[visibleIndex] == index { visibleIndex += 1 }
        }
        let visible = String(decoding: offsets.map { hardBoundaries.contains($0) ? 0x0A : units[$0] }, as: UTF16.self)
        // Keep one structural line per visible line so inserted source escapes
        // still map to their original UTF-16 positions. Soft continuations use
        // list indentation; source block markers are escaped exactly as listLines.
        let separators: Set<UInt16> = [0x0A, 0x0D, 0x2029, 0x2028, 0x0B, 0x0C]
        var structuralLines: [String] = [], lineStart = 0, rangeIndex = 0
        var previousListRange: Int?
        for end in 0...offsets.count where end == offsets.count || hardBoundaries.contains(offsets[end]) || separators.contains(units[offsets[end]]) {
            let source = lineStart < offsets.count ? offsets[lineStart] : units.count
            while rangeIndex < nativeListParagraphs.count, nativeListParagraphs[rangeIndex].upperBound <= source { rangeIndex += 1 }
            let line = String(decoding: offsets[lineStart..<end].map { units[$0] }, as: UTF16.self)
            if rangeIndex < nativeListParagraphs.count, nativeListParagraphs[rangeIndex].contains(source) {
                let continuation = previousListRange == rangeIndex
                let content = continuation ? String(line.drop { $0 == " " || $0 == "\t" }) : line
                structuralLines.append((continuation ? "  " : "- ") + escapingListMarker(content))
                previousListRange = rangeIndex
            } else {
                structuralLines.append(line)
                previousListRange = nil
            }
            lineStart = end + 1
        }
        let projection = MarkdownLiteral.escapeProjection(visible, boundaries: visibleBoundaries, paragraphSeparators: [0x0A, 0x0D, 0x2029], softSeparators: [0x2028, 0x0B, 0x0C], structuralText: structuralLines.joined(separator: "\n"))
        var after = Array(repeating: 0, count: units.count), before: Set<Int> = []
        for (index, source) in offsets.enumerated() {
            after[source] = projection.after[index]
            if projection.before.contains(index) { before.insert(source) }
        }
        return (after, before)
    }

    // MARK: - Paragraph rendering

    /// The Markdown list marker a ListStyle produces at the base indent level.
    private enum ListMarker { case bullet, ordered }

    /// A rendered paragraph: a heading (never takes a list marker and breaks an
    /// ordered run) or a body paragraph (may become a list item).
    private enum RenderedParagraph { case heading(String), body(String) }

    /// List numbering and joining state for one body storage. `inlineBlocks`
    /// threads it through the segments it renders between inline tables.
    private struct ListState {
        var lastList: UInt64?      // list style of the immediately preceding paragraph, if a list item
        var orderedList: UInt64?   // style of the ordered run currently counting
        var counter = "0"
        var markerWidth = 2
        var afterInlineTable = false
    }

    /// Renders a UTF-16 range as Markdown: split into paragraphs at true paragraph
    /// separators (not soft line breaks) and render each — a heading prefixed with
    /// `#`s, a list item prefixed with `-`/`N.`, otherwise a plain body paragraph
    /// (all with inline emphasis/links). Consecutive items of the same list render
    /// tight (one newline); everything else is separated by a blank line. Interior
    /// whitespace and soft breaks are left for `PagesConverter.normalize` to fold.
    /// With `continuesParagraph`, the range opens mid-paragraph (just after an
    /// inline table), so that first fragment is plain text: it neither takes a
    /// marker nor counts again.
    private static func renderParagraphs(_ body: BodyStorage, _ range: Range<Int>,
                                         objects: [UInt64: IWAArchive.Object],
                                         lists: inout ListState, continuesParagraph: Bool, flushEmptyAtEnd: Bool = false) throws -> String {
        var parts: [(text: String, tight: Bool, inList: Bool)] = []   // tight = join to previous with one newline
        // Empty list items (a bare marker, still numbered) wait here until their list
        // continues with a nonempty item, so an interior blank item keeps its place
        // while trailing ones don't leave dangling markers.
        var pendingEmpty: [(text: String, tight: Bool, inList: Bool)] = []
        var start = range.lowerBound
        var index = range.lowerBound
        var fragment = continuesParagraph
        while index <= range.upperBound {
            if index == range.upperBound, start == index, !flushEmptyAtEnd { break }
            if fragment, index == range.upperBound || isParagraphSeparator(body.units[index]) {
                fragment = false
                switch renderParagraph(body, start ..< index, objects: objects) {
                case .heading(let text)?, .body(let text)?:
                    let rendered = lists.lastList == nil ? text : listLines(text).map {
                        String(repeating: " ", count: lists.markerWidth) + escapingListMarker($0)
                    }.joined(separator: "\n")
                    parts.append((rendered, false, lists.lastList != nil))
                case nil: break
                }
                start = index + 1
            } else if index == range.upperBound || isParagraphSeparator(body.units[index]) {
                // Attachments split rendering, but style/restart semantics belong
                // to the complete source paragraph, including its post-table text.
                var paragraphStart = start
                while paragraphStart > 0, !isParagraphSeparator(body.units[paragraphStart - 1]) { paragraphStart -= 1 }
                var paragraphEnd = index
                while paragraphEnd < body.units.count, !isParagraphSeparator(body.units[paragraphEnd]) { paragraphEnd += 1 }
                let paragraphRange = paragraphStart..<paragraphEnd
                let visibleStart = paragraphRange.first { !isDroppedUnit(body.units[$0]) }
                let listStyle = visibleStart == nil ? referenceID(at: paragraphStart, in: body.listStyles)
                    : majorityStyle(body.units, body.listStyles, paragraphRange, total: body.units.count, includeUnstyled: true)
                let paragraphStyle = majorityStyle(body.units, body.paragraphStyles, paragraphRange, total: body.units.count)
                let isHeading = headingLevel(styleName(paragraphStyle, objects: objects)) != nil
                let listKind = isHeading ? nil : listStyle.flatMap { body.listMarkers[$0] }
                switch renderParagraph(body, start ..< index, objects: objects) {
                case .heading(let text)?:
                    parts.append((text, false, false))
                    pendingEmpty = []
                    lists.lastList = nil; lists.orderedList = nil; lists.afterInlineTable = false
                case .body(let text)?:
                    if let listKind {
                        let afterTable = lists.afterInlineTable
                        let (marker, tight) = try nextListMarker(listKind, style: listStyle, at: visibleStart ?? start, body, &lists)
                        if afterTable, !tight { parts.append((MarkdownLiteral.listRestartBoundary, false, false)) }
                        if tight { parts += pendingEmpty }
                        pendingEmpty = []
                        parts.append((listItem(marker + " ", text), tight, lists.lastList != nil))
                    } else {
                        parts.append((text, false, false))
                        pendingEmpty = []
                        lists.lastList = nil; lists.orderedList = nil; lists.afterInlineTable = false
                    }
                case nil:
                    if let listKind {
                        // An empty list item still takes a number (Pages shows its marker).
                        let afterTable = lists.afterInlineTable
                        let (marker, tight) = try nextListMarker(listKind, style: listStyle, at: visibleStart ?? start, body, &lists)
                        if afterTable, !tight { parts.append((MarkdownLiteral.listRestartBoundary, false, false)) }
                        if !tight { pendingEmpty = [] }
                        pendingEmpty.append((marker, tight, lists.lastList != nil))
                    } else {
                        // An empty paragraph that isn't a list item breaks the run: a
                        // following same-style list restarts its numbering and is set
                        // off by a blank line, not tight-joined.
                        pendingEmpty = []
                        lists.lastList = nil; lists.orderedList = nil; lists.afterInlineTable = false
                    }
                }
                start = index + 1
            }
            if index < range.upperBound, body.units[index] == 0x0D,
               index + 1 < range.upperBound, body.units[index + 1] == 0x0A {
                index += 1
                start = index + 1
            }
            index += 1
        }
        // A table attachment is visible content: emit pending empty markers
        // before the table, so a split cannot discard a numbered item.
        if flushEmptyAtEnd { parts += pendingEmpty }
        var output = ""
        for (i, part) in parts.enumerated() {
            if i > 0 {
                if !part.tight, part.inList, parts[i - 1].inList {
                    // A blank alone also permits loose-list continuation. Keep
                    // native restarts distinct even without an inline table.
                    output += "\n\n" + MarkdownLiteral.listRestartBoundary
                }
                output += part.tight ? "\n" : "\n\n"
            }
            output += part.text
        }
        return output
    }

    /// The marker (`-` or `N.`) for the next list paragraph and whether it joins the
    /// previous item tightly, advancing the numbering state. An explicit restart
    /// ("Start at N" / a new list) wins; otherwise a change of list style starts a
    /// fresh count and the same style continues it. A restarted list is its own
    /// list, so it is set off by a blank line rather than tight-joined.
    private static func nextListMarker(_ kind: ListMarker, style: UInt64?, at offset: Int,
                                       _ body: BodyStorage, _ lists: inout ListState) throws -> (marker: String, tight: Bool) {
        defer { lists.afterInlineTable = false }
        switch kind {
        case .bullet:
            let restart = listRestart(at: offset, in: body.listRestarts)
            let tight = lists.lastList != nil && (restart == 0 || (restart == nil && style == lists.lastList))
            lists.lastList = style; lists.orderedList = nil; lists.markerWidth = 2
            return ("-", tight)
        case .ordered:
            let restart = listRestart(at: offset, in: body.listRestarts)
            if let restart, restart > 0 {
                lists.counter = String(restart - 1); lists.orderedList = style
            } else if lists.orderedList == nil || (restart == nil && style != lists.orderedList) {
                lists.counter = "0"; lists.orderedList = style
            }
            lists.counter = incrementDecimal(lists.counter)
            let tight = lists.lastList != nil && (restart == 0 || (restart == nil && style == lists.lastList))
            lists.orderedList = style
            let representable = lists.counter.count <= 9
            lists.lastList = representable ? style : nil
            lists.markerWidth = representable ? lists.counter.count + 2 : 0
            return (lists.counter + (representable ? "." : "\\."), representable && tight)
        }
    }

    /// Only true paragraph terminators split paragraphs; soft line breaks (U+2028,
    /// U+000B, U+000C) stay inside the paragraph and become newlines via `normalize`.
    private static func isParagraphSeparator(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2029
    }

    /// A list item: `marker` + the item text, with every soft-break continuation
    /// line indented to the marker's width so a multi-line item stays one Markdown
    /// list item instead of spilling its later lines into a separate paragraph.
    /// Whitespace the author typed after a soft break is dropped first, so the only
    /// leading spaces are the indent — which `PagesConverter.normalize` keeps on list
    /// continuation lines. Consecutive soft breaks collapse to one (a blank line
    /// would end the item). Each line's leading list-marker-like text is escaped so
    /// it stays literal content rather than opening a nested list.
    private static func listItem(_ marker: String, _ text: String) -> String {
        marker + listLines(text).joined(separator: "\n" + String(repeating: " ", count: marker.count))
    }

    private static func listLines(_ text: String) -> [String] {
        let softBreaks: Set<Unicode.Scalar> = ["\n", "\r", "\u{2028}", "\u{000B}", "\u{000C}"]
        var lines: [String] = []
        var line = String.UnicodeScalarView()
        var atLineStart = false
        for scalar in text.unicodeScalars {
            if softBreaks.contains(scalar) {
                if !atLineStart { lines.append(String(line)); line = .init(); atLineStart = true }
                continue
            }
            if atLineStart {
                if scalar == " " || scalar == "\t" { continue }
                atLineStart = false
            }
            line.append(scalar)
        }
        if !atLineStart { lines.append(String(line)) }
        return lines.map(escapingListMarker)
    }

    /// `line` with a leading list marker (`- x`, `* x`, `+ x`, `1. x`, `1) x`)
    /// backslash-escaped, so inside a list item it reads as text: CommonMark would
    /// otherwise open a nested list there, splitting one Pages item into several.
    static func escapingListMarker(_ line: String) -> String { MarkdownLiteral.escapeBlockStart(line) }

    /// The explicit list-number restart for the paragraph starting at `index`, or
    /// nil when it continues the current count. Paragraph data (storage field 6) is a
    /// run table of `{1: charOffset, 2: list level, 3: restart}`; Pages sets the
    /// restart on the first item of each list (and to N for "Start at N"), 0 to
    /// continue.
    private static func listRestart(at index: Int, in runs: [(offset: Int, value: UInt64)]) -> UInt64? {
        var low = 0
        var high = runs.count - 1
        var value: UInt64?
        while low <= high {                               // last run at or before `index`
            let mid = (low + high) / 2
            if runs[mid].offset <= index { value = runs[mid].value; low = mid + 1 } else { high = mid - 1 }
        }
        return value
    }

    /// Advance without imposing Markdown's nine-digit marker limit on Pages data.
    private static func incrementDecimal(_ value: String) -> String {
        var digits = Array(value.utf8)
        for index in digits.indices.reversed() {
            if digits[index] < 57 { digits[index] += 1; return String(decoding: digits, as: UTF8.self) }
            digits[index] = 48
        }
        return "1" + String(decoding: digits, as: UTF8.self)
    }

    /// The paragraph-data run table (storage field 6) as sorted `(offset, restart)`
    /// pairs. Level (field 2) isn't read yet: nested items render flat.
    private static func listRestarts(in storage: IWAArchive.Object) -> [(offset: Int, value: UInt64)] {
        var runs: [(offset: Int, value: UInt64)] = []
        var reader = ProtobufReader(storage.payload)
        while let outer = reader.next() {
            guard outer.number == 6, case .length(let wrapper) = outer.value else { continue }
            var wrapperReader = ProtobufReader(wrapper)
            while let entry = wrapperReader.next() {
                guard entry.number == 1, case .length(let runBytes) = entry.value else { continue }
                var offset: Int?
                var restart: UInt64 = 0
                var runReader = ProtobufReader(runBytes)
                while let field = runReader.next() {
                    switch (field.number, field.value) {
                    case (1, .varint(let value)): offset = Int(exactly: value)
                    case (3, .varint(let value)): restart = value
                    default: continue
                    }
                }
                if let offset { runs.append((offset, restart)) }
            }
        }
        return runs.sorted { $0.offset < $1.offset }
    }

    /// One paragraph rendered to Markdown, or nil when it holds no text. A heading is
    /// flattened to a single, space-separated line and not emphasized (it's already a
    /// heading) but keeps its hyperlinks; a body paragraph keeps its interior spacing
    /// and gains inline emphasis and hyperlinks. The list marker (if any) is applied
    /// by `renderParagraphs`, which holds the ordered-list counter.
    private static func renderParagraph(_ body: BodyStorage, _ range: Range<Int>,
                                        objects: [UInt64: IWAArchive.Object]) -> RenderedParagraph? {
        let style = majorityStyle(body.units, body.paragraphStyles, range, total: body.units.count)
        if let level = headingLevel(styleName(style, objects: objects)) {
            let label = renderInline(body, range, emphasis: false)   // links kept, emphasis suppressed
            guard !label.isEmpty else { return nil }
            let line = label.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return .heading(String(repeating: "#", count: level) + " " + line)
        }
        let rendered = renderInline(body, range)
        return rendered.isEmpty ? nil : .body(rendered)
    }

    // MARK: - Inline emphasis & links

    /// Renders a paragraph's text with inline hyperlinks and — when `emphasis` is on
    /// — bold/italic. Visible units are grouped first by hyperlink (so a link is a
    /// single `[label](url)`), then by bold/italic within. Soft breaks
    /// (U+000B/U+000C/U+2028) are kept for `PagesConverter.normalize` to fold to
    /// newlines, but the attachment placeholder and the controls `normalize` deletes
    /// are skipped so markup never wraps a character that later vanishes (e.g. a bold
    /// section-break sentinel leaving a stray `****`). Headings pass `emphasis: false`
    /// (already emphasized) but keep their links.
    private static func renderInline(_ body: BodyStorage, _ range: Range<Int>,
                                     emphasis: Bool = true) -> String {
        var items: [(unit: UInt16, bold: Bool, italic: Bool, url: String?)] = []
        for index in range {
            let unit = body.units[index]
            if unit == 0xFFFC || isStrippedControl(unit) { continue }
            var trait: (bold: Bool, italic: Bool)?
            if emphasis { trait = referenceID(at: index, in: body.characterStyles).flatMap { body.traits[$0] } }
            let url = referenceID(at: index, in: body.smartFields).flatMap { body.links[$0] }
            if body.escapedBackslashes.before.contains(index) { items.append((0x5C, trait?.bold ?? false, trait?.italic ?? false, url)) }
            items.append((unit, trait?.bold ?? false, trait?.italic ?? false, url))
            for _ in 0..<body.escapedBackslashes.after[index] { items.append((unit, trait?.bold ?? false, trait?.italic ?? false, url)) }
        }
        var output = ""
        var i = 0
        while i < items.count {
            let url = items[i].url
            var j = i
            while j < items.count, items[j].url == url { j += 1 }
            let inner = renderEmphasis(items[i ..< j])
            if let url, !inner.isEmpty {
                output += "[\(escapeLinkLabel(inner))](\(escapeLinkDestination(url)))"
            } else {
                output += inner
            }
            i = j
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Renders a run of attributed units (constant hyperlink) by grouping consecutive
    /// units with the same bold/italic and wrapping each group with emphasis markers.
    private static func renderEmphasis(_ items: ArraySlice<(unit: UInt16, bold: Bool, italic: Bool, url: String?)>) -> String {
        var output = ""
        var i = items.startIndex
        while i < items.endIndex {
            let bold = items[i].bold
            let italic = items[i].italic
            var j = i
            while j < items.endIndex, items[j].bold == bold, items[j].italic == italic { j += 1 }
            let text = String(decoding: items[i ..< j].map(\.unit), as: UTF16.self)
            output += emphasize(text, bold: bold, italic: italic)
            i = j
        }
        return output
    }

    /// Wraps `text` in `**`/`*` for bold/italic, keeping the markers hugging the text
    /// (` **word** ` rather than `** word **`), matching the other converters.
    private static func emphasize(_ text: String, bold: Bool, italic: Bool) -> String {
        guard bold || italic else { return text }
        let isSpace: (Character) -> Bool = { $0 == " " || $0 == "\t" }
        let afterLeading = text.drop(while: isSpace)
        let leading = String(text.prefix(text.count - afterLeading.count))
        let trailingCount = afterLeading.reversed().prefix(while: isSpace).count
        let trailing = String(afterLeading.suffix(trailingCount))
        var core = String(afterLeading.dropLast(trailingCount))
        guard !core.isEmpty else { return text }
        if italic { core = "*\(core)*" }
        if bold { core = "**\(core)**" }
        return leading + core + trailing
    }

    private static func escapeLinkLabel(_ text: String) -> String {
        var output = "", slashes = 0
        for character in text.unicodeScalars {
            if character == "\\" { output.unicodeScalars.append(character); slashes += 1; continue }
            if "[]".unicodeScalars.contains(character), slashes.isMultiple(of: 2) { output.append("\\") }
            output.unicodeScalars.append(character); slashes = 0
        }
        return output
    }

    /// Spaces or parentheses break a bare inline-link destination; wrap such URLs in
    /// `<>` (a valid CommonMark destination form).
    private static func escapeLinkDestination(_ url: String) -> String {
        let url = url.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E")
        return (url.contains(" ") || url.contains("(") || url.contains(")")) ? "<\(url)>" : url
    }

    // MARK: - Style & run resolution

    /// The ParagraphStyle id covering the most *visible* units of `range`. Control
    /// and object-replacement units (which `normalize` later strips) don't vote, so
    /// a section-break sentinel sitting before a short heading can't outweigh the
    /// heading's own run; runs without a style id don't vote either. Runs are sorted
    /// and contiguous, so the runs overlapping `range` form a slice found by binary
    /// search.
    private static func majorityStyle(_ units: [UInt16], _ runs: [(offset: Int, id: UInt64?)],
                                      _ range: Range<Int>, total: Int, includeUnstyled: Bool = false) -> UInt64? {
        guard !runs.isEmpty else { return nil }
        var low = 0
        var high = runs.count - 1
        var first = runs.count
        while low <= high {
            let mid = (low + high) / 2
            let runEnd = mid + 1 < runs.count ? runs[mid + 1].offset : total
            if runEnd > range.lowerBound { first = mid; high = mid - 1 } else { low = mid + 1 }
        }
        var best: UInt64?
        var bestOverlap = 0
        for index in first ..< runs.count {
            let run = runs[index]
            guard run.offset < range.upperBound else { break }
            if run.id == nil && !includeUnstyled { continue }
            let runEnd = index + 1 < runs.count ? runs[index + 1].offset : total
            var overlap = 0
            for position in max(range.lowerBound, run.offset) ..< min(range.upperBound, runEnd)
            where !isDroppedUnit(units[position]) { overlap += 1 }
            if overlap > bestOverlap { bestOverlap = overlap; best = run.id }
        }
        return best
    }

    /// Units that won't survive into visible heading text — C0/C1 controls and soft
    /// breaks (which `PagesConverter.normalize` strips or folds to newlines) and the
    /// object-replacement placeholder — so they don't get a vote in the heading-style
    /// tally. (Body rendering keeps soft breaks and lets `normalize` clean controls.)
    private static func isDroppedUnit(_ unit: UInt16) -> Bool {
        if unit == 0x09 || unit == 0x0A { return false }
        return unit <= 0x1F || (0x7F ... 0x9F).contains(unit) || unit == 0xFFFC
    }

    /// A control unit `PagesConverter.normalize` deletes outright, so inline
    /// rendering skips it rather than wrap it in emphasis/link markup that would be
    /// stranded once the control is gone (e.g. `****`). Tab and the breaks normalize
    /// keeps or folds to a newline — U+0009, U+000A–U+000D, U+2028 — are not stripped.
    private static func isStrippedControl(_ unit: UInt16) -> Bool {
        if unit == 0x09 || (0x0A ... 0x0D).contains(unit) { return false }
        return unit <= 0x1F || (0x7F ... 0x9F).contains(unit)
    }

    /// The reference id of the run covering `index` (the last run starting at or
    /// before it), or nil if none — or the covering run carries no reference. Runs
    /// are sorted by offset.
    private static func referenceID(at index: Int, in runs: [(offset: Int, id: UInt64?)]) -> UInt64? {
        var low = 0
        var high = runs.count - 1
        var result: UInt64?
        while low <= high {
            let mid = (low + high) / 2
            if runs[mid].offset <= index { result = runs[mid].id; low = mid + 1 } else { high = mid - 1 }
        }
        return result
    }

    /// A storage run table (a wrapper of repeated `{1: charOffset, 2: reference}`)
    /// for the given field, sorted by offset. A run keeps a nil id when it carries an
    /// offset but no reference, so a boundary that *ends* a span — e.g. where a
    /// hyperlink stops — is preserved rather than absorbed into the previous run.
    private static func indexedReferences(in storage: IWAArchive.Object,
                                          field: Int) -> [(offset: Int, id: UInt64?)] {
        var runs: [(offset: Int, id: UInt64?)] = []
        var reader = ProtobufReader(storage.payload)
        while let outer = reader.next() {
            guard outer.number == field, case .length(let wrapper) = outer.value else { continue }
            var wrapperReader = ProtobufReader(wrapper)
            while let entry = wrapperReader.next() {
                guard entry.number == 1, case .length(let runBytes) = entry.value else { continue }
                var offset: Int?
                var id: UInt64?
                var runReader = ProtobufReader(runBytes)
                while let runField = runReader.next() {
                    switch (runField.number, runField.value) {
                    case (1, .varint(let value)): offset = Int(exactly: value)
                    case (2, .length(let reference)): id = referencedID(in: reference)
                    default: continue
                    }
                }
                if let offset { runs.append((offset, id)) }
            }
        }
        return runs.sorted { $0.offset < $1.offset }
    }

    /// The bold/italic traits of a CharacterStyle, resolved through its parent chain
    /// (properties archive field 11: bold = field 1, italic = field 2). A trait the
    /// style doesn't set itself is inherited from a named preset (e.g. "Strong" /
    /// "Emphasis"), mirroring how `styleName` resolves names; an explicit value wins
    /// over the parents'. Underline (field 11 of that archive) has no Markdown form
    /// and is dropped, matching the other converters.
    private static func characterTraits(of styleID: UInt64, in objects: [UInt64: IWAArchive.Object],
                                        visited: Set<UInt64> = []) -> (bold: Bool, italic: Bool) {
        guard !visited.contains(styleID), let object = objects[styleID] else { return (false, false) }
        var reader = ProtobufReader(object.payload)
        var properties: [UInt8]?
        while let field = reader.next() {
            if field.number == 11, case .length(let bytes) = field.value { properties = bytes; break }
        }
        var bold: Bool?
        var italic: Bool?
        if let properties {
            var propertyReader = ProtobufReader(properties)
            while let field = propertyReader.next() {
                switch (field.number, field.value) {
                case (1, .varint(let value)): bold = value != 0
                case (2, .varint(let value)): italic = value != 0
                default: continue
                }
            }
        }
        // Fill any trait this style doesn't set itself from the parent chain.
        if bold == nil || italic == nil {
            var seen = visited
            seen.insert(styleID)
            for parent in styleArchive(object).parents {
                let inherited = characterTraits(of: parent, in: objects, visited: seen)
                if bold == nil, inherited.bold { bold = true }
                if italic == nil, inherited.italic { italic = true }
            }
        }
        return (bold ?? false, italic ?? false)
    }

    /// The URL of a HyperlinkField smart field (field 2).
    private static func hyperlinkURL(of fieldID: UInt64,
                                     in objects: [UInt64: IWAArchive.Object]) -> String? {
        guard let object = objects[fieldID] else { return nil }
        var reader = ProtobufReader(object.payload)
        while let field = reader.next() {
            if field.number == 2, case .length(let bytes) = field.value { return String(bytes: bytes, encoding: .utf8) }
        }
        return nil
    }

    /// The list marker a ListStyle (field 7 → TSWP.ListStyleArchive) applies at the
    /// base indent level, from the first entry of its per-level marker-type array
    /// (field 11): 2 = bullet, 3 = ordered/number; any other value (0 = none, image
    /// bullets, …) is not a list. A style that inherits its marker array instead of
    /// carrying its own resolves through the parent chain (as names/traits do).
    /// Nesting levels beyond the first aren't resolved yet, so nested items render flat.
    private static func listMarker(of listStyleID: UInt64, in objects: [UInt64: IWAArchive.Object], remainingWork: inout Int) -> ListMarker? {
        // Iterative DFS preserves parent precedence, revisits ancestors only at a shorter depth,
        // and bounds work on hostile acyclic graphs as well as cycles.
        var pending: [(UInt64, Int)] = [(listStyleID, 0)]
        var seen: [UInt64: Int] = [:]
        var remaining = 4096
        while let (id, depth) = pending.popLast(), remaining > 0, remainingWork > 0 {
            remaining -= 1
            remainingWork -= 1
            guard depth < 64, depth < (seen[id] ?? Int.max), let object = objects[id] else { continue }
            seen[id] = depth
            var hasMarker = false
            var reader = ProtobufReader(object.payload)
            markerFields: while let field = reader.next() {
                guard field.number == 11 else { continue }
                // Field 11 is a repeated varint; take level 0. It may be unpacked (one
                // varint field per level) or packed (all levels in one length field).
                let level0: UInt64?
                switch field.value {
                case .varint(let value): level0 = value
                case .length(let bytes): level0 = firstPackedVarint(bytes)
                default: level0 = nil
                }
                guard let level0 else { continue }
                hasMarker = true
                switch level0 {
                case 2: return .bullet
                case 3: return .ordered
                default: break markerFields
                }
            }
            if !hasMarker {
                for parent in styleArchive(object).parents.reversed() where depth + 1 < (seen[parent] ?? Int.max) {
                    guard pending.count < 4096 else { break }
                    pending.append((parent, depth + 1))
                }
            }
        }
        return nil
    }

    /// The first base-128 varint in `bytes` — reads level 0 of a *packed* repeated
    /// field. Returns nil on a truncated or over-long (> 64-bit) varint.
    private static func firstPackedVarint(_ bytes: [UInt8]) -> UInt64? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        for byte in bytes {
            guard shift < 64, shift != 63 || byte & 0x7F <= 1 else { return nil }
            value |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { return value }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }

    /// The display name of a ParagraphStyle, resolved through its parent chain (an
    /// anonymous override inherits its name from a named preset like "Title").
    private static func styleName(_ styleID: UInt64?, objects: [UInt64: IWAArchive.Object],
                                  visited: Set<UInt64> = []) -> String? {
        guard let styleID, !visited.contains(styleID), let object = objects[styleID] else { return nil }
        let (name, parents) = styleArchive(object)
        if let name { return name }
        var seen = visited
        seen.insert(styleID)
        for parent in parents {
            if let resolved = styleName(parent, objects: objects, visited: seen) { return resolved }
        }
        return nil
    }

    /// A style's TSS.StyleArchive (field 1): its name (sub-field 1) and parent
    /// style references (sub-fields 3 and 5).
    private static func styleArchive(_ object: IWAArchive.Object) -> (name: String?, parents: [UInt64]) {
        var archive: [UInt8]?
        var reader = ProtobufReader(object.payload)
        while let field = reader.next() {
            if field.number == 1, case .length(let bytes) = field.value { archive = bytes; break }
        }
        guard let archive else { return (nil, []) }
        var name: String?
        var parents: [UInt64] = []
        var sub = ProtobufReader(archive)
        while let field = sub.next() {
            switch (field.number, field.value) {
            case (1, .length(let bytes)): name = String(bytes: bytes, encoding: .utf8)
            case (3, .length(let reference)), (5, .length(let reference)):
                if let id = referencedID(in: reference) { parents.append(id) }
            default: continue
            }
        }
        return (name, parents)
    }

    /// Markdown heading level for a paragraph-style name: Title → 1, Subtitle → 2,
    /// Heading N → N+1 (so "Title" outranks "Heading 1"), capped at 6. Other styles
    /// (Body, lists, …) aren't headings.
    private static func headingLevel(_ name: String?) -> Int? {
        guard let name else { return nil }
        let lower = name.lowercased()
        if lower.hasPrefix("title") { return 1 }
        if lower.hasPrefix("subtitle") { return 2 }
        if lower.hasPrefix("heading") {
            let number = Int(name.filter(\.isNumber)) ?? 1
            return min(number + 1, 6)
        }
        return nil
    }

    // MARK: - Object graph

    private static func buildObjects(_ streams: [[UInt8]], objectBudget: IWAObjectBudget? = nil, decoded: ((Int, [IWAArchive.Object]) -> Void)? = nil) -> [UInt64: IWAArchive.Object] {
        let budget = objectBudget ?? IWAObjectBudget()
        var objects: [UInt64: IWAArchive.Object] = [:]
        for (index, stream) in streams.enumerated() {
            guard !Task.isCancelled else { return [:] }
            let parsed = IWAArchive.objects(in: stream, objectBudget: budget)
            decoded?(index, parsed)
            for object in parsed {
                guard !Task.isCancelled else { return [:] }
                guard budget.reserve(256) else { return [:] }
                objects[object.identifier] = object
            }
        }
        return budget.active ? objects : [:]
    }

    /// Maps each content table's tile id to its rendered Markdown. A table model
    /// (6001/6316) references its tile plus the datalists backing the cells: a
    /// rich-text list (`f1==8`, via RichTextPayload → Storage) and/or an
    /// inline-text list (`f1==1`, text stored directly in the entry). Cells choose
    /// between them by value type; dates live in the cell record itself.
    private static func reconstructTables(_ objects: [UInt64: IWAArchive.Object], budget: IWAOutputBudget? = nil, objectBudget: IWAObjectBudget? = nil, preserveCellWhitespace: Bool = false) -> [UInt64: String] {
        let copies = objectBudget ?? IWAObjectBudget()
        let output = budget ?? IWAOutputBudget()
        // The implicit allowance is checked through the caller's shared object
        // budget, including early exits during data-list reconstruction.
        defer { if !output.active { copies.fail() } }
        var tileIDs: Set<UInt64> = []
        for object in objects.values {
            guard copies.active, output.active else { return [:] }
            if object.type == tileType { tileIDs.insert(object.identifier) }
        }
        guard !tileIDs.isEmpty else { return [:] }

        var storageCache: [UInt64: String] = [:]
        var richMaps: [UInt64: [UInt32: String]] = [:]
        var inlineMaps: [UInt64: [UInt32: String]] = [:]
        var formatMaps: [UInt64: [UInt32: NumberFormat]] = [:]
        for object in objects.values where object.type == dataListType {
            guard copies.active, output.active else { return [:] }
            // Dispatch on list_type (field 1) so each datalist's entries are fully
            // parsed at most once — rich and inline text are mutually exclusive.
            var listType: UInt64?
            var reader = ProtobufReader(object.payload, objectBudget: copies)
            while let field = reader.next() {
                if field.number == 1, case .varint(let type) = field.value { listType = type; break }
            }
            if listType == stringListType {
                if let map = richTextMap(object, objects: objects, cache: &storageCache, budget: output, objectBudget: copies) { richMaps[object.identifier] = map }
            } else if listType == inlineListType {
                if let map = inlineTextMap(object, budget: output, objectBudget: copies) { inlineMaps[object.identifier] = map }
            } else if listType == formatListType {
                if let map = numberFormatMap(object, budget: output, objectBudget: copies) { formatMaps[object.identifier] = map }
            }
        }

        var byTile: [UInt64: String] = [:]
        for object in objects.values where tableModelTypes.contains(object.type) {
            guard copies.active, output.active else { return [:] }
            let positions = tableTiles(object, available: tileIDs, objectBudget: copies)
            guard let first = positions.first, byTile[first.id] == nil else { continue }
            let rich = object.references.lazy.compactMap { richMaps[$0] }.first ?? [:]
            var inline = object.references.lazy.compactMap { inlineMaps[$0] }.first
            if inline == nil, !inlineMaps.isEmpty,
               let id = dataStoreReference(field: 4, in: object, objectBudget: copies) {
                inline = inlineMaps[id]
            }
            let formats = dataStoreReference(field: 22, in: object, objectBudget: copies).flatMap { formatMaps[$0] } ?? [:]
            var grid: [[String?]] = []
            for position in positions {
                guard copies.active, output.active, let tile = objects[position.id] else { continue }
                mergeTile(tile, rowOffset: position.offset ?? grid.count, rich: rich, inline: inline ?? [:], formats: formats,
                          grid: &grid, budget: output, objectBudget: copies, preserveCellWhitespace: preserveCellWhitespace)
            }
            if let markdown = render(grid: grid, budget: output) { byTile[first.id] = markdown }
        }
        guard copies.active, output.active else { return [:] }

        return byTile
    }

    private static func tableTiles(_ model: IWAArchive.Object, available: Set<UInt64>, objectBudget: IWAObjectBudget) -> [(id: UInt64, offset: Int?)] {
        var result: [(id: UInt64, offset: Int?)] = [], seen: Set<UInt64> = []
        var modelReader = ProtobufReader(model.payload, objectBudget: objectBudget)
        while let field = modelReader.next() {
            guard field.number == 4, case .length(let store) = field.value else { continue }
            var storeReader = ProtobufReader(store, objectBudget: objectBudget)
            while let field = storeReader.next() {
                guard field.number == 3, case .length(let storage) = field.value else { continue }
                var reader = ProtobufReader(storage, objectBudget: objectBudget)
                var positions: [(UInt64, UInt64)] = [], size: UInt64 = 256
                while let field = reader.next() {
                    if field.number == 2, case .varint(let value) = field.value { size = value }
                    if field.number == 1, case .length(let bytes) = field.value {
                        var entry = ProtobufReader(bytes, objectBudget: objectBudget), index: UInt64?, id: UInt64?
                        while let value = entry.next() {
                            if value.number == 1, case .varint(let number) = value.value { index = number }
                            if value.number == 2, case .length(let ref) = value.value { id = referencedID(in: ref, objectBudget: objectBudget) }
                        }
                        if let index, let id, available.contains(id) {
                            guard objectBudget.reserve(32) else { return [] }
                            positions.append((index, id))
                        }
                    }
                }
                guard size > 0, size <= 1_000_000 else { objectBudget.fail(); return [] }
                for (index, id) in positions.sorted(by: { $0.0 < $1.0 }) where seen.insert(id).inserted {
                    guard index <= 999_999 / size else { objectBudget.fail(); return [] }
                    result.append((id, Int(index * size)))
                }
            }
        }
        for id in model.references where available.contains(id) && seen.insert(id).inserted {
            guard objectBudget.reserve(32) else { return [] }
            result.append((id, nil))
        }
        return result
    }

    /// DataStore (model field 4) references the inline string table at field 4
    /// and the modern number-format table at field 22.
    private static func dataStoreReference(field number: Int, in model: IWAArchive.Object, objectBudget: IWAObjectBudget) -> UInt64? {
        var reader = ProtobufReader(model.payload, objectBudget: objectBudget)
        while let field = reader.next() {
            if field.number == 4, case .length(let store) = field.value,
               let id = reference(field: number, in: store, objectBudget: objectBudget) {
                return id
            }
        }
        return nil
    }

    private static func reference(field number: Int, in payload: [UInt8], objectBudget: IWAObjectBudget) -> UInt64? {
        var reader = ProtobufReader(payload, objectBudget: objectBudget)
        while let field = reader.next() {
            if field.number == number, case .length(let bytes) = field.value {
                return referencedID(in: bytes, objectBudget: objectBudget)
            }
        }
        return nil
    }

    // MARK: - Inline attachments

    /// A body storage's drawable attachment runs (field 9, a wrapper of repeated
    /// runs), sorted by character index. Each run pairs a ￼ with the attached
    /// object's id; for a table that object (TSWP attachment, type 2003) leads on
    /// to the TableInfo → model → tile.
    private static func attachmentRuns(in storage: IWAArchive.Object) -> [(charIndex: Int, objectID: UInt64)] {
        var runs: [(charIndex: Int, objectID: UInt64)] = []
        var reader = ProtobufReader(storage.payload)
        while let field = reader.next() {
            guard field.number == 9, case .length(let wrapper) = field.value else { continue }
            var wrapperReader = ProtobufReader(wrapper)
            while let entry = wrapperReader.next() {
                guard entry.number == 1, case .length(let runBytes) = entry.value else { continue }
                var charIndex: Int?
                var objectID: UInt64?
                var runReader = ProtobufReader(runBytes)
                while let runField = runReader.next() {
                    switch (runField.number, runField.value) {
                    case (1, .varint(let index)): charIndex = Int(exactly: index)   // nil (skip run) on overflow
                    case (2, .length(let reference)): objectID = referencedID(in: reference)
                    default: continue
                    }
                }
                if let charIndex, let objectID { runs.append((charIndex, objectID)) }
            }
        }
        return runs.sorted { $0.charIndex < $1.charIndex }
    }

    /// Bounded breadth-first walk from an attachment object to a referenced tile
    /// (2003 → TableInfo 6000 → model 6001/6316 → tile 6002), returning the first
    /// tile that has a reconstructed table — or nil (e.g. for an image).
    private static func reachableTile(from start: UInt64, objects: [UInt64: IWAArchive.Object],
                                      tiles: Set<UInt64>) -> UInt64? {
        var frontier = [start]
        var visited: Set<UInt64> = [start]
        for _ in 0..<5 {
            var next: [UInt64] = []
            for id in frontier {
                guard let object = objects[id] else { continue }
                for reference in object.references {
                    if tiles.contains(reference) { return reference }
                    if visited.insert(reference).inserted { next.append(reference) }
                }
            }
            if next.isEmpty { break }
            frontier = next
        }
        return nil
    }

    /// A storage's body text (concatenated `repeated string text`, field 3) when
    /// it's a body storage (`kind` 0 or absent); nil for header/footer/etc.
    private static func bodyStorageText(_ storage: IWAArchive.Object) -> String? {
        var runs: [String] = []
        var reader = ProtobufReader(storage.payload)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (1, .varint(let kind)):
                guard kind == 0 else { return nil }   // header/footer/etc.: skip without decoding the rest
            case (3, .length(let bytes)):
                if let run = String(bytes: bytes, encoding: .utf8) { runs.append(run) }
            default:
                continue
            }
        }
        return runs.joined()
    }

    // MARK: - DataList (string store)

    /// Resolves a rich-text DataList (`list_type == 8`): entry key → text by
    /// following the RichTextPayload reference (field 9 → type 6218) to its
    /// TSWP.StorageArchive (2001). Returns nil for other list types or no text.
    /// Field-order independent.
    private static func richTextMap(_ object: IWAArchive.Object,
                                    objects: [UInt64: IWAArchive.Object], cache: inout [UInt64: String], budget: IWAOutputBudget?, objectBudget: IWAObjectBudget) -> [UInt32: String]? {
        var listType: UInt64?
        var entries: [(key: UInt32, payload: UInt64)] = []
        var reader = ProtobufReader(object.payload, objectBudget: objectBudget)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (1, .varint(let type)):
                listType = type
            case (3, .length(let entryBytes)):
                guard budget?.reserve(48) != false else { return nil }
                if let entry = dataListEntry(entryBytes, objectBudget: objectBudget) { entries.append(entry) }
            default:
                continue
            }
        }
        guard listType == stringListType else { return nil }

        var map: [UInt32: String] = [:]
        for entry in entries {
            guard !Task.isCancelled, budget?.reserve(64) != false else { return nil }
            guard let richText = objects[entry.payload], richText.type == richTextPayloadType,
                  let storageID = referencedID(in: richText.payload, objectBudget: objectBudget),
                  let storage = objects[storageID], storage.type == storageType else { continue }
            if let text = cache[storageID] { map[entry.key] = text }
            else {
                let text = storageText(storage.payload, budget: budget, objectBudget: objectBudget)
                guard budget?.active != false else { return nil }
                cache[storageID] = text
                map[entry.key] = text
            }
        }
        return map.isEmpty ? nil : map
    }

    /// Resolves an inline-text DataList (`list_type == 1`): entry key → text stored
    /// directly in the entry (field 3). Keynote tables (and some Pages cells) use
    /// this instead of the rich-text list. Returns nil for other types or no text.
    private static func inlineTextMap(_ object: IWAArchive.Object, budget: IWAOutputBudget?, objectBudget: IWAObjectBudget) -> [UInt32: String]? {
        var listType: UInt64?
        var map: [UInt32: String] = [:]
        var reader = ProtobufReader(object.payload, objectBudget: objectBudget)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (1, .varint(let type)):
                listType = type
            case (3, .length(let entryBytes)):
                var key: UInt32?
                var text: String?
                var entryReader = ProtobufReader(entryBytes, objectBudget: objectBudget)
                while let entryField = entryReader.next() {
                    switch (entryField.number, entryField.value) {
                    case (1, .varint(let k)): key = UInt32(truncatingIfNeeded: k)
                    case (3, .length(let bytes)):
                        guard budget?.reserve(bytes.count) != false else { return nil }
                        text = String(bytes: bytes, encoding: .utf8)
                    default: continue
                    }
                }
                if let key, let text {
                    guard budget?.reserve(64) != false else { return nil }
                    map[key] = text
                }
            default:
                continue
            }
        }
        guard listType == inlineListType else { return nil }
        return map.isEmpty ? nil : map
    }

    /// One DataList entry: key (field 1) + RichTextPayload id (field 9 → field 1).
    private static func dataListEntry(_ bytes: [UInt8], objectBudget: IWAObjectBudget) -> (key: UInt32, payload: UInt64)? {
        var key: UInt32?
        var payload: UInt64?
        var reader = ProtobufReader(bytes, objectBudget: objectBudget)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (1, .varint(let k)):
                key = UInt32(truncatingIfNeeded: k)
            case (9, .length(let sub)):
                payload = referencedID(in: sub, objectBudget: objectBudget)
            default:
                continue
            }
        }
        guard let key, let payload else { return nil }
        return (key, payload)
    }

    /// Reads a referenced object id out of field 1 — either a bare varint id or a
    /// TSP.Reference sub-message whose field 1 is the id. Used for both the
    /// DataList entry → RichTextPayload and RichTextPayload → Storage hops.
    static func referencedID(in bytes: [UInt8], objectBudget: IWAObjectBudget? = nil) -> UInt64? {
        let copies = objectBudget ?? IWAObjectBudget()
        var readers = [ProtobufReader(bytes, objectBudget: copies)]
        while !readers.isEmpty {
            guard copies.active else { return nil }
            guard let field = readers[readers.count - 1].next() else { readers.removeLast(); continue }
            guard field.number == 1 else { continue }
            switch field.value {
            case .varint(let id): return id
            case .length(let sub):
                guard readers.count < 64, copies.reserve(64) else { copies.fail(); return nil }
                readers.append(ProtobufReader(sub, objectBudget: copies))
            default: continue
            }
        }
        return nil
    }

    /// TSWP.StorageArchive text: the concatenated `repeated string text` (field 3).
    private static func storageText(_ payload: [UInt8], budget: IWAOutputBudget?, objectBudget: IWAObjectBudget) -> String {
        var runs: [String] = []
        var byteCount = 0
        var reader = ProtobufReader(payload, objectBudget: objectBudget)
        while let field = reader.next() {
            if field.number == 3, case .length(let bytes) = field.value {
                guard budget?.reserve(bytes.count, copies: 2) != false,
                      budget?.reserve(32) != false else { return "" }
                if let run = String(bytes: bytes, encoding: .utf8) {
                    byteCount += run.utf8.count
                    runs.append(run)
                }
            }
        }
        guard !Task.isCancelled, budget?.reserve(byteCount) != false else { return "" }
        return runs.joined()
    }

    // MARK: - Tile (cell grid)

    /// Place tile-local row indexes in the model's native tile range. Missing
    /// rows stay absent, and sparse placement is admitted before padding.
    private static func mergeTile(_ tile: IWAArchive.Object, rowOffset: Int,
                                  rich: [UInt32: String], inline: [UInt32: String], formats: [UInt32: NumberFormat], grid: inout [[String?]],
                                  budget: IWAOutputBudget, objectBudget: IWAObjectBudget, preserveCellWhitespace: Bool) {
        var reader = ProtobufReader(tile.payload, objectBudget: objectBudget), ordinal = 0
        while let field = reader.next() {
            if field.number == 5, case .length(let rowBytes) = field.value {
                var rowReader = ProtobufReader(rowBytes, objectBudget: objectBudget)
                var local = UInt64(ordinal)
                while let row = rowReader.next() {
                    if row.number == 1, case .varint(let index) = row.value { local = index; break }
                }
                guard rowOffset >= 0, rowOffset < 1_000_000, local < UInt64(1_000_000 - rowOffset) else {
                    objectBudget.fail(); return
                }
                let index = rowOffset + Int(local)
                if index >= grid.count {
                    let count = index - grid.count + 1
                    guard budget.reserve(count, copies: 32) else { return }
                    grid += Array(repeating: [], count: count)
                }
                grid[index] = cellTexts(inRow: rowBytes, rich: rich, inline: inline, formats: formats, budget: budget, objectBudget: objectBudget, preserveCellWhitespace: preserveCellWhitespace)
                ordinal += 1
            }
        }
    }

    /// One TileRowInfo: prefer the modern cell buffer and offsets (fields 6/7).
    /// Older rows carry the pair at fields 3/4. Offset 0xFFFF is an absent cell.
    private static func cellTexts(inRow rowBytes: [UInt8],
                                  rich: [UInt32: String], inline: [UInt32: String], formats: [UInt32: NumberFormat], budget: IWAOutputBudget?, objectBudget: IWAObjectBudget, preserveCellWhitespace: Bool) -> [String?] {
        var modernBuffer: [UInt8]?
        var modernOffsets: [UInt8]?
        var legacyBuffer: [UInt8]?
        var legacyOffsets: [UInt8]?
        var legacyOffsetWidth = 1
        var reader = ProtobufReader(rowBytes, objectBudget: objectBudget)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (3, .length(let bytes)): legacyBuffer = bytes
            case (4, .length(let bytes)): legacyOffsets = bytes
            case (6, .length(let bytes)): modernBuffer = bytes
            case (7, .length(let bytes)): modernOffsets = bytes
            case (8, .varint(let wide)): legacyOffsetWidth = wide == 0 ? 1 : 4
            default: continue
            }
        }
        if modernBuffer == nil, modernOffsets == nil, let legacyBuffer, let legacyOffsets {
            return legacyCellTexts(in: legacyBuffer, offsets: legacyOffsets, offsetWidth: legacyOffsetWidth,
                                   inline: inline, budget: budget, preserveCellWhitespace: preserveCellWhitespace)
        }
        let buffer = modernBuffer ?? []
        let offsets = modernOffsets ?? []
        var cells: [String?] = []
        var i = 0
        while i + 1 < offsets.count {
            guard !Task.isCancelled, budget?.reserveCell() != false else { return [] }
            let offset = Int(offsets[i]) | (Int(offsets[i + 1]) << 8)
            i += 2
            cells.append(offset == 0xFFFF ? nil : cellText(in: buffer, at: offset, rich: rich, inline: inline, formats: formats, budget: budget, preserveCellWhitespace: preserveCellWhitespace))
        }
        while let last = cells.last, last == nil { cells.removeLast() }   // trim trailing absent cells
        return cells
    }

    private static func legacyCellTexts(in buffer: [UInt8], offsets: [UInt8], offsetWidth: Int,
                                        inline: [UInt32: String], budget: IWAOutputBudget?,
                                        preserveCellWhitespace: Bool) -> [String?] {
        var cells: [String?] = []
        var pending: (column: Int, offset: Int)?
        var i = 0
        while i + 1 < offsets.count {
            guard !Task.isCancelled, budget?.reserveCell() != false else { return [] }
            let units = Int(offsets[i]) | (Int(offsets[i + 1]) << 8)
            i += 2
            if units == 0xFFFF {
                cells.append(nil)
                continue
            }
            let column = cells.count
            cells.append("")
            let offset = units * offsetWidth
            guard offset < buffer.count else { continue }
            // The next stored cell bounds the previous record. An out-of-range
            // offset leaves its own cell blank without hiding valid neighbors.
            if let pending {
                cells[pending.column] = legacyCellText(in: buffer, at: pending.offset, end: offset, inline: inline,
                                                       budget: budget, preserveCellWhitespace: preserveCellWhitespace)
            }
            pending = (column, offset)
        }
        if let pending {
            cells[pending.column] = legacyCellText(in: buffer, at: pending.offset, end: buffer.count, inline: inline,
                                                   budget: budget, preserveCellWhitespace: preserveCellWhitespace)
        }
        while let last = cells.last, last == nil { cells.removeLast() }
        return cells
    }

    /// Version 4 has a presence mask at +4, followed by optional fields after
    /// its 12-byte header. See https://oss.sheetjs.com/notes/iwa/#old-storage.
    private static func legacyCellText(in buffer: [UInt8], at offset: Int, end: Int,
                                       inline: [UInt32: String], budget: IWAOutputBudget?,
                                       preserveCellWhitespace: Bool) -> String {
        guard offset + 12 <= end, buffer[offset] == 0x04,
              let fields = readUInt32(buffer, at: offset + 4) else { return "" }
        // Metadata keys before the cell values each occupy four bytes.
        let values = offset + 12 + (fields & 0x3F8E).nonzeroBitCount * 4
        let stringBytes = fields & 0x10 != 0 ? 4 : 0
        let numberBytes = fields & 0x20 != 0 ? 8 : 0
        switch buffer[offset + 1] {
        case inlineTextCell:
            guard stringBytes > 0, values + stringBytes <= end,
                  let key = readUInt32(buffer, at: values), let text = inline[key],
                  budget?.reserve(text.utf8.count, copies: 6) != false else { return "" }
            return cleanCell(text, preservingBoundaryWhitespace: preserveCellWhitespace, budget: budget)
        case numberCell:
            let position = values + stringBytes
            guard numberBytes > 0, position + numberBytes <= end,
                  let value = readDouble(buffer, at: position), value.isFinite else { return "" }
            let text = String(value)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        case dateCell:
            let position = values + stringBytes + numberBytes
            guard fields & 0x40 != 0, position + 8 <= end,
                  let seconds = readDouble(buffer, at: position) else { return "" }
            return isoDate(seconds)
        default:
            return ""
        }
    }

    /// The rendered text of a cell record (`05 <type> …`): rich or inline text via
    /// the string maps (key is a little-endian uint32 at +12), or a date (double,
    /// seconds since 2001-01-01, at +12), or a number / currency value (decimal128
    /// at +12, in its decimal, currency or percentage format), a Boolean double, or an explicit error state. Duration cells aren't decoded yet. Returns "" (a present-but-empty
    /// cell) on any unhandled type or out-of-bounds read.
    private static func cellText(in buffer: [UInt8], at offset: Int,
                                 rich: [UInt32: String], inline: [UInt32: String], formats: [UInt32: NumberFormat], budget: IWAOutputBudget?, preserveCellWhitespace: Bool) -> String {
        guard offset >= 0, offset + 2 <= buffer.count, buffer[offset] == 0x05 else { return "" }
        switch buffer[offset + 1] {
        case richTextCell:
            guard let key = readUInt32(buffer, at: offset + 12) else { return "" }
            let text = rich[key] ?? ""
            guard budget?.reserve(text.utf8.count, copies: 6) != false else { return "" }
            return cleanCell(text, preservingBoundaryWhitespace: preserveCellWhitespace, budget: budget)
        case inlineTextCell:
            guard let key = readUInt32(buffer, at: offset + 12) else { return "" }
            let text = inline[key] ?? ""
            guard budget?.reserve(text.utf8.count, copies: 6) != false else { return "" }
            return cleanCell(text, preservingBoundaryWhitespace: preserveCellWhitespace, budget: budget)
        case dateCell:
            guard let seconds = readDouble(buffer, at: offset + 12) else { return "" }
            return isoDate(seconds)
        case booleanCell:
            guard let value = readDouble(buffer, at: offset + 12), value.isFinite else { return "" }
            return value > 0 ? "true" : "false"
        case errorCell:
            // The bytes after the header are flagged style/formula/error-table
            // IDs, not an inline error enum. Some native files have no error
            // table detail; retain the error state without inventing its kind.
            return "#ERROR!"
        case numberCell, currencyCell:
            // A currency cell keys its currency format; a number cell, or a
            // currency cell without one, keys the number format.
            let currency = buffer[offset + 1] == currencyCell ? formatKey(in: buffer, at: offset, bit: 14) : nil
            let format = (currency ?? formatKey(in: buffer, at: offset, bit: 13)).flatMap { formats[$0] }
            return decimalString(in: buffer, at: offset + 12, format: format)
        default:
            return ""
        }
    }

    /// A number or formula-result cell stores its value as an IEEE-754 decimal128
    /// (16 bytes, little-endian) at offset +12. Decodes the full 113-bit
    /// coefficient (any precision) into a decimal string — plain for everyday
    /// magnitudes, scientific notation for extreme exponents. Returns "" only for
    /// the rare large-coefficient encoding (combination field 0b11) or out-of-bounds.
    /// A supported `format` presents the same digits.
    private static func decimalString(in buffer: [UInt8], at offset: Int, format: NumberFormat? = nil) -> String {
        guard offset >= 0, offset + 16 <= buffer.count else { return "" }
        let high = buffer[offset + 15]
        guard (high >> 5) & 0x3 != 0x3 else { return "" }     // large-coefficient form
        let exponent = ((Int(high & 0x7F) << 7) | Int(buffer[offset + 14] >> 1)) - 6176
        // Coefficient is the low 113 bits: bytes 0-13 (112 bits) + bit 112.
        var coefficient = Array(buffer[offset ..< offset + 14])
        coefficient.append(buffer[offset + 14] & 1)
        let digits = decimalDigits(coefficient)
        if let format, let shown = format.display(negative: high & 0x80 != 0, digits: digits, exponent: exponent) { return shown }
        return formatDecimal(negative: high & 0x80 != 0, digits: digits, exponent: exponent)
    }

    /// Formats `digits × 10^exponent` (`digits` from `decimalDigits`): a plain
    /// decimal for everyday magnitudes — trimming trailing
    /// fractional zeros (420×10⁻² → "4.2", 35×10⁻² → "0.35") — or scientific
    /// notation when the magnitude is extreme (e.g. "1E-200"), so no valid value
    /// is dropped. A zero coefficient is always "0".
    private static func formatDecimal(negative: Bool, digits: String, exponent: Int) -> String {
        if digits == "0" { return "0" }
        let sign = negative ? "-" : ""

        // Exponent if written with a single leading digit (d.ddd × 10^adjusted).
        let adjusted = exponent + digits.count - 1
        guard adjusted >= -6, adjusted < 21 else {     // extreme magnitude → scientific
            var mantissa = String(digits.first!)
            var fraction = String(digits.dropFirst())
            while fraction.hasSuffix("0") { fraction.removeLast() }
            if !fraction.isEmpty { mantissa += "." + fraction }
            return sign + mantissa + "E\(adjusted)"
        }

        var result: String
        if exponent >= 0 {
            result = digits + String(repeating: "0", count: exponent)
        } else {
            var padded = digits
            let fractionCount = -exponent
            if padded.count <= fractionCount {
                padded = String(repeating: "0", count: fractionCount - padded.count + 1) + padded
            }
            let split = padded.index(padded.endIndex, offsetBy: -fractionCount)
            let integerPart = String(padded[..<split])
            var fractionPart = String(padded[split...])
            while fractionPart.hasSuffix("0") { fractionPart.removeLast() }
            result = fractionPart.isEmpty ? integerPart : integerPart + "." + fractionPart
        }
        return sign + result
    }

    /// Decimal string of a little-endian magnitude, via repeated division by 10.
    /// Returns "0" when the magnitude is zero.
    private static func decimalDigits(_ littleEndianMagnitude: [UInt8]) -> String {
        var value = littleEndianMagnitude
        var digits = ""
        while value.contains(where: { $0 != 0 }) {
            var remainder = 0
            for i in stride(from: value.count - 1, through: 0, by: -1) {
                let current = (remainder << 8) | Int(value[i])
                value[i] = UInt8(current / 10)
                remainder = current % 10
            }
            digits = String(remainder) + digits
        }
        return digits.isEmpty ? "0" : digits
    }

    /// Cell records store optional fields after the 12-byte header in flag-bit
    /// order (flags are the uint32 at +8): decimal128 (bit 0), a double and
    /// seconds (bits 1–2), then 4-byte ids, including the number (bit 13) and
    /// currency (bit 14) format keys.
    private static func formatKey(in buffer: [UInt8], at offset: Int, bit: Int) -> UInt32? {
        guard let flags = readUInt32(buffer, at: offset + 8), flags & (1 << bit) != 0 else { return nil }
        var position = offset + 12
        for lower in 0 ..< bit where flags & (1 << lower) != 0 { position += lower == 0 ? 16 : (lower < 3 ? 8 : 4) }
        return readUInt32(buffer, at: position)
    }

    /// A number-format DataList (`list_type == 2`): entry key → its
    /// TSK.FormatStructArchive (field 6), for the formats `NumberFormat` applies.
    private static func numberFormatMap(_ object: IWAArchive.Object, budget: IWAOutputBudget?, objectBudget: IWAObjectBudget) -> [UInt32: NumberFormat]? {
        var listType: UInt64?
        var map: [UInt32: NumberFormat] = [:]
        var reader = ProtobufReader(object.payload, objectBudget: objectBudget)
        while let field = reader.next() {
            switch (field.number, field.value) {
            case (1, .varint(let type)):
                listType = type
            case (3, .length(let entryBytes)):
                var key: UInt32?
                var format: NumberFormat?
                var entryReader = ProtobufReader(entryBytes, objectBudget: objectBudget)
                while let entryField = entryReader.next() {
                    switch (entryField.number, entryField.value) {
                    case (1, .varint(let k)): key = UInt32(truncatingIfNeeded: k)
                    case (6, .length(let bytes)): format = NumberFormat(bytes, objectBudget: objectBudget)
                    default: continue
                    }
                }
                if let key, let format {
                    guard budget?.reserve(64) != false else { return nil }
                    map[key] = format
                }
            default:
                continue
            }
        }
        guard listType == formatListType else { return nil }
        return map.isEmpty ? nil : map
    }

    /// The decimal, currency and percentage formats, presented with Numbers'
    /// English separators. Fixed decimal places pad a value but never round its
    /// stored digits away, so the text keeps the cell's exact value.
    struct NumberFormat: Equatable {
        enum Style: Equatable { case decimal, percent, currency(symbol: String) }
        let style: Style
        let decimalPlaces: Int?          // nil: automatic
        let groupsThousands: Bool
        let parenthesizesNegatives: Bool

        /// English (CLDR) symbols; other ISO codes print as "CHF 12.50".
        private static let currencySymbols: [String: String] = [
            "USD": "$", "EUR": "€", "GBP": "£", "JPY": "¥", "CNY": "CN¥", "INR": "₹", "KRW": "₩", "ILS": "₪",
            "CAD": "CA$", "AUD": "A$", "NZD": "NZ$", "HKD": "HK$", "MXN": "MX$", "BRL": "R$", "TWD": "NT$"
        ]

        /// Reads format_type (1), decimal_places (2), currency_code (3),
        /// negative_style (4), show_thousands_separator (5) and
        /// use_accounting_style (6). Other format types keep the stored value.
        init?(_ bytes: [UInt8], objectBudget: IWAObjectBudget) {
            var type: UInt64?, places: UInt64?, code: [UInt8]?, negativeStyle: UInt64 = 0
            var grouping = false, accounting = false
            var reader = ProtobufReader(bytes, objectBudget: objectBudget)
            while let field = reader.next() {
                switch (field.number, field.value) {
                case (1, .varint(let value)): type = value
                case (2, .varint(let value)): places = value
                case (3, .length(let value)): code = value
                case (4, .varint(let value)): negativeStyle = value
                case (5, .varint(let value)): grouping = value != 0
                case (6, .varint(let value)): accounting = value != 0
                default: continue
                }
            }
            switch type {
            case 256: style = .decimal
            case 258: style = .percent
            case 257:
                guard let code, code.count == 3, code.allSatisfy({ (65...90).contains($0) }) else { return nil }
                let iso = String(decoding: code, as: UTF8.self)
                style = .currency(symbol: Self.currencySymbols[iso] ?? iso + " ")
            default: return nil
            }
            // 253 is automatic. More places than a decimal128's 34 digits isn't
            // a usable fixed format.
            if let places, places != 253 {
                guard places <= 34 else { return nil }
                decimalPlaces = Int(places)
            } else {
                decimalPlaces = nil
            }
            groupsThousands = grouping
            // Negative styles 2 and 3 are parentheses (3 also red); the minus
            // sign stands in for red-only, which text can't show.
            parenthesizesNegatives = negativeStyle == 2 || negativeStyle == 3 || accounting
        }

        /// `digits × 10^exponent` in this format, or nil for an extreme magnitude,
        /// which keeps `formatDecimal`'s scientific notation.
        func display(negative: Bool, digits: String, exponent: Int) -> String? {
            let zero = digits == "0"
            let exponent = zero ? 0 : exponent + (style == .percent ? 2 : 0)
            let adjusted = exponent + digits.count - 1
            guard adjusted >= -6, adjusted < 21 else { return nil }
            var integer: String, fraction: String
            if exponent >= 0 {
                integer = digits + String(repeating: "0", count: exponent)
                fraction = ""
            } else {
                let padded = String(repeating: "0", count: max(0, 1 - exponent - digits.count)) + digits
                let split = padded.index(padded.endIndex, offsetBy: exponent)
                integer = String(padded[..<split])
                fraction = String(padded[split...])
            }
            let places = decimalPlaces ?? 0
            while fraction.count > places, fraction.hasSuffix("0") { fraction.removeLast() }
            if fraction.count < places { fraction += String(repeating: "0", count: places - fraction.count) }
            integer = String(integer.drop(while: { $0 == "0" }))
            if integer.isEmpty { integer = "0" }
            if groupsThousands {
                var grouped = ""
                for (index, digit) in integer.enumerated() {
                    if index > 0, (integer.count - index) % 3 == 0 { grouped.append(",") }
                    grouped.append(digit)
                }
                integer = grouped
            }
            var body = fraction.isEmpty ? integer : integer + "." + fraction
            switch style {
            case .decimal: break
            case .percent: body += "%"
            case .currency(let symbol): body = symbol + body
            }
            guard negative, !zero else { return body }
            return parenthesizesNegatives ? "(" + body + ")" : "-" + body
        }
    }

    private static func readUInt32(_ buffer: [UInt8], at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= buffer.count else { return nil }
        return UInt32(buffer[offset]) | (UInt32(buffer[offset + 1]) << 8)
            | (UInt32(buffer[offset + 2]) << 16) | (UInt32(buffer[offset + 3]) << 24)
    }

    private static func readDouble(_ buffer: [UInt8], at offset: Int) -> Double? {
        guard offset >= 0, offset + 8 <= buffer.count else { return nil }
        var bits: UInt64 = 0
        for k in 0 ..< 8 { bits |= UInt64(buffer[offset + k]) << (8 * k) }
        return Double(bitPattern: bits)
    }

    /// Formats iWork's reference date as a date, retaining a non-midnight time.
    /// Computed arithmetically — no `DateFormatter`, which is allocation-free and
    /// avoids a shared static formatter (not `Sendable` under Swift 6). Implausible
    /// magnitudes return "".
    private static func isoDate(_ secondsSinceReference: Double) -> String {
        guard secondsSinceReference.isFinite, abs(secondsSinceReference) < 4e11 else { return "" }
        // Days since 1970-01-01 (2001-01-01 is 11_323 days after 1970-01-01).
        // Keep only decimal precision supported by the stored Double. Rounding
        // integer units within a day avoids exposing subtraction artifacts and
        // carries a rounded final fraction into the following second/day.
        let digits = min(9, max(0, Int(floor(-log10(secondsSinceReference.ulp)))))
        let scale = Int64(pow(10.0, Double(digits)))
        var referenceDays = floor(secondsSinceReference / 86_400)
        let daySeconds = secondsSinceReference - referenceDays * 86_400
        var units = Int64((daySeconds * Double(scale)).rounded())
        if units >= 86_400 * scale { referenceDays += 1; units = 0 }
        let days = Int(referenceDays) + 11_323
        // Howard Hinnant's civil-from-days algorithm.
        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp < 10 ? mp + 3 : mp - 9
        let year = yoe + era * 400 + (month <= 2 ? 1 : 0)
        func pad(_ value: Int, _ width: Int) -> String {
            var string = String(value)
            while string.count < width { string = "0" + string }
            return string
        }
        let date = "\(pad(year, 4))-\(pad(month, 2))-\(pad(day, 2))"
        guard units != 0 else { return date }
        let whole = Int(units / scale)
        var time = "\(pad(whole / 3600, 2)):\(pad((whole / 60) % 60, 2)):\(pad(whole % 60, 2))"
        let fraction = units % scale
        if fraction != 0 {
            var fractionalDigits = pad(Int(fraction), digits)
            while fractionalDigits.hasSuffix("0") { fractionalDigits.removeLast() }
            time += "." + fractionalDigits
        }
        return date + "T" + time
    }

    // MARK: - Markdown rendering

    /// Renders a grid of cell strings as a GitHub-flavored Markdown table (first
    /// row is the header). Returns nil if there are no columns or no non-empty
    /// cell, so empty/placeholder tables are skipped.
    private static func render(grid: [[String?]], budget: IWAOutputBudget?) -> String? {
        guard !Task.isCancelled, budget?.active != false else { return nil }
        let columnCount = grid.map(\.count).max() ?? 0
        guard columnCount > 0,
              grid.contains(where: { $0.contains { $0?.isEmpty == false } }) else { return nil }
        // Admit dense row padding, line fragments, and the final joined string
        // before allocating any of them. Two copies cover line + joined output.
        if let budget {
            guard budget.reserveGrid(rows: grid.count, columns: columnCount),
                  budget.reserve(columnCount, copies: 12), budget.reserve(2) else { return nil }
            for row in grid {
                guard budget.reserve(columnCount, copies: 6), budget.reserve(4) else { return nil }
                for cell in row {
                    guard budget.reserve(cell?.utf8.count ?? 0, copies: 2) else { return nil }
                }
            }
        }
        let rows: [[String]] = grid.map { row in row.map { $0 ?? "" } }
        func line(_ row: [String]) -> String {
            let padded = row + Array(repeating: "", count: max(0, columnCount - row.count))
            return "| " + padded.joined(separator: " | ") + " |"
        }
        var lines = [line(rows[0])]
        lines.append("| " + Array(repeating: "---", count: columnCount).joined(separator: " | ") + " |")
        for row in rows.dropFirst() {
            guard !Task.isCancelled else { return nil }
            lines.append(line(row))
        }
        guard !Task.isCancelled else { return nil }
        return lines.joined(separator: "\n")
    }

    /// Cleans a cell's raw storage text for a Markdown table cell, mirroring
    /// `PagesConverter.normalize`:
    ///  • folds every line/paragraph separator (CR-LF, CR, LF, and the Unicode
    ///    separators iWork uses) to a single space so a multi-line cell stays on
    ///    one row — CR-LF first, so it collapses to one space, not two;
    ///  • drops the U+FFFC object-replacement sentinel (image / embedded-object
    ///    placeholders) and C0/C1 control characters that aren't real text, so a
    ///    placeholder-only cell becomes empty (and an all-placeholder table is
    ///    skipped) rather than rendering as visible garbage;
    ///  • escapes backslash and pipe so the text can't break the table; and
    ///  • trims surrounding whitespace unless the producer owns its preservation.
    static func cleanCell(_ text: String, preservingBoundaryWhitespace: Bool = false, budget: IWAOutputBudget? = nil) -> String {
        var escaped = ""
        var previousCR = false
        let punctuation = #"\`*_{}[]<>|&~$"#.unicodeScalars
        for (index, scalar) in text.unicodeScalars.enumerated() {
            if index.isMultiple(of: 1024), Task.isCancelled { return "" }
            if scalar == "\n", previousCR { previousCR = false; continue }
            previousCR = scalar == "\r"
            let value = scalar.value
            if [0x0A, 0x0D, 0x2028, 0x2029, 0x0B, 0x0C].contains(value) {
                escaped += " "
            } else if value == 0x09 || (value > 0x1F && !(0x7F...0x9F).contains(value) && value != 0xFFFC) {
                if punctuation.contains(scalar) { escaped += "\\" }
                escaped.unicodeScalars.append(scalar)
            }
        }
        guard preservingBoundaryWhitespace else { return escaped.trimmingCharacters(in: .whitespaces) }
        let scalars = escaped.unicodeScalars
        var firstContent: Int?, lastContent = -1, count = 0
        for (index, scalar) in scalars.enumerated() {
            if index.isMultiple(of: 1024), Task.isCancelled { return "" }
            if !CharacterSet.whitespaces.contains(scalar) {
                if firstContent == nil { firstContent = index }
                lastContent = index
            }
            count += 1
        }
        let first = firstContent ?? count
        func encoded(_ index: Int, _ scalar: UnicodeScalar) -> Bool {
            index < first || index > lastContent || scalar == "\t"
        }
        var growth = 0
        for (index, scalar) in scalars.enumerated() {
            if index.isMultiple(of: 1024), Task.isCancelled { return "" }
            guard encoded(index, scalar) else { continue }
            var value = scalar.value, digits = 1
            while value >= 10 { digits += 1; value /= 10 }
            growth += 3 + digits - scalar.utf8.count
        }
        // Existing cleaning copies are already admitted by cellText; debit the
        // exact additional entity bytes before constructing the expanded result.
        guard budget?.reserve(growth, copies: 2) != false else { return "" }
        var preserved = ""
        preserved.reserveCapacity(escaped.utf8.count + growth)
        for (index, scalar) in scalars.enumerated() {
            if index.isMultiple(of: 1024), Task.isCancelled { return "" }
            if encoded(index, scalar) { preserved += "&#\(scalar.value);" }
            else { preserved.unicodeScalars.append(scalar) }
        }
        return preserved
    }
}
