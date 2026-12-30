import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import ZIPFoundation

/// Locations of the workbook's cell data. Reads only the OOXML package metadata.
struct SpreadsheetPackage {
    struct Sheet: Equatable {
        let name: String
        let partPath: String
    }

    let sheets: [Sheet]
    let sharedStringsPath: String?
    let workbookPath: String
    let isSigned: Bool

    private let package: PowerPointPackage
    private static let metadataLimit = 8 * 1024 * 1024
    private static let betaNamespace = "http://schemas.microsoft.com/office/excel/2006/2"
    private static let officeRelationshipNamespaces = [
        "http://schemas.openxmlformats.org/officeDocument/2006/relationships",
        "http://purl.oclc.org/ooxml/officeDocument/relationships",
    ]

    init(archive: Archive) throws {
        // PowerPoint uses the same OPC entry identities and bounded ZIP reads.
        let package = PowerPointPackage(archive: archive)
        self.package = package
        var remainingMetadataBytes = 2 * Self.metadataLimit
        let root = try Self.parse(.relationships, from: "_rels/.rels", in: package, remainingBytes: &remainingMetadataBytes)
        isSigned = root.relationships.values.contains {
            $0.type == "http://schemas.openxmlformats.org/package/2006/relationships/digital-signature/origin"
        }
        let offices = root.relationships.values.filter { $0.isType("officeDocument") }
        guard offices.count == 1, let office = offices.first else { throw PicoDocsError.fileCorrupted }
        let workbookPath = try office.path(relativeTo: "", in: package)
        self.workbookPath = workbookPath
        let directory = (workbookPath as NSString).deletingLastPathComponent
        let workbookName = (workbookPath as NSString).lastPathComponent
        let prefix = directory.isEmpty ? "" : directory + "/"
        let links = try Self.parse(
            .relationships, from: prefix + "_rels/" + workbookName + ".rels",
            in: package, remainingBytes: &remainingMetadataBytes
        )
        let workbook = try Self.parse(.workbook, from: workbookPath, in: package, remainingBytes: &remainingMetadataBytes)

        // Preserve the previous import order for Office 2007 beta packages.
        // Current OOXML packages follow the workbook's declared sheet order.
        let references = workbook.isBetaWorkbook ? workbook.sheets.sorted {
            (links.relationships[$0.id]?.order ?? Int.max) < (links.relationships[$1.id]?.order ?? Int.max)
        } : workbook.sheets
        sheets = try references.compactMap { reference in
            try Task.checkCancellation()
            guard let relationship = links.relationships[reference.id] else { throw PicoDocsError.fileCorrupted }
            guard relationship.isType("worksheet") else { return nil }
            return Sheet(name: reference.name, partPath: try relationship.path(relativeTo: directory, in: package))
        }
        let strings = links.relationships.values.filter { $0.isType("sharedStrings") }
        guard strings.count <= 1 else { throw PicoDocsError.fileCorrupted }
        if let stringsLink = strings.first {
            sharedStringsPath = try stringsLink.path(relativeTo: directory, in: package)
        } else {
            // Older imports supported conventional workbooks whose producer
            // omitted the relationship for the conventional shared-string part.
            let conventional = workbookPath == "xl/workbook.xml" ? package.entry("xl/sharedStrings.xml") : nil
            sharedStringsPath = conventional?.type == .file ? conventional?.path : nil
        }
        try package.check()
    }

    func readPart(_ path: String, maximumBytes: Int) throws -> Data {
        let data = package.read(path, maximumBytes: maximumBytes)
        try package.check()
        guard let data else { throw PicoDocsError.fileCorrupted }
        return data
    }

    /// Resolve every linked object against the owning part, using the same
    /// bounded, package-local rules as worksheet discovery.
    func gridLinks(from owner: String, relationships: String, expected: [String: String]) throws -> [String: String] {
        let invalid = PicoDocsError.fileCorrupted
        var budget = Self.metadataLimit
        let links = try Self.parse(.relationships, from: relationships, in: package, remainingBytes: &budget)
        guard links.relationships.count == expected.count else { throw invalid }
        let directory = (owner as NSString).deletingLastPathComponent
        var paths: [String: String] = [:]
        for (id, kind) in expected {
            guard let link = links.relationships[id], link.isType(kind) else { throw invalid }
            paths[id] = try link.path(relativeTo: directory, in: package)
        }
        try package.check()
        return paths
    }

    private struct Relationship {
        let type: String
        let target: String
        let mode: String?
        let order: Int

        func isType(_ name: String) -> Bool {
            SpreadsheetPackage.officeRelationshipNamespaces.contains { type == $0 + "/" + name }
        }

        func path(relativeTo directory: String, in package: PowerPointPackage) throws -> String {
            guard mode == nil || mode == "Internal", target.utf8.count <= 32 * 1024 else {
                throw PicoDocsError.fileCorrupted
            }
            let target = PowerPointConverter.collapsedXMLURI(target)
            guard !target.isEmpty else { throw PicoDocsError.fileCorrupted }
            // Preserve encoded part names but reject targets outside the OPC root.
            var depth = target.hasPrefix("/") ? 0 : directory.split(separator: "/").count
            for component in target.split(separator: "/") {
                if component == ".." {
                    guard depth > 0 else { throw PicoDocsError.fileCorrupted }
                    depth -= 1
                } else if component != "." {
                    depth += 1
                }
            }
            let resolved = PowerPointConverter.resolvePartPath(target, relativeTo: directory)
            guard let entry = package.entry(resolved), entry.type == .file else { throw PicoDocsError.fileCorrupted }
            // Future readers can use the exact ZIP name, including percent-triplet case.
            return entry.path
        }
    }

    private enum Metadata {
        case relationships
        case workbook

        func acceptsRoot(_ element: String, namespace: String?) -> Bool {
            switch self {
            case .relationships:
                return element == "Relationships" && namespace == "http://schemas.openxmlformats.org/package/2006/relationships"
            case .workbook:
                return element == "workbook" && [
                    "http://schemas.openxmlformats.org/spreadsheetml/2006/main",
                    "http://purl.oclc.org/ooxml/spreadsheetml/main",
                    SpreadsheetPackage.betaNamespace,
                ].contains(namespace ?? "")
            }
        }
    }

    private static func parse(
        _ metadata: Metadata, from path: String, in package: PowerPointPackage, remainingBytes: inout Int
    ) throws -> MetadataParser {
        let data = package.read(path, maximumBytes: min(metadataLimit, remainingBytes))
        try package.check()
        guard let data, PowerPointXML.lexicalPreflight(data) else {
            try Task.checkCancellation()
            throw PicoDocsError.fileCorrupted
        }
        remainingBytes -= data.count
        let delegate = MetadataParser(metadata: metadata)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = metadata == .workbook
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let parsed = parser.parse()
        try Task.checkCancellation()
        guard parsed, delegate.sawRoot else { throw PicoDocsError.fileCorrupted }
        return delegate
    }

    private final class MetadataParser: NSObject, XMLParserDelegate {
        let metadata: Metadata
        var relationships: [String: Relationship] = [:]
        var sheets: [(name: String, id: String)] = []
        var sawRoot = false
        private var rootNamespace: String?
        var isBetaWorkbook: Bool { rootNamespace == SpreadsheetPackage.betaNamespace }
        private var depth = 0
        private var inSheets = false
        private var namespaces: [String: [String]] = [:]
        private var sheetRelationshipIDs: Set<String> = []

        init(metadata: Metadata) { self.metadata = metadata }

        func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
            namespaces[prefix, default: []].append(namespaceURI)
        }

        func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
            namespaces[prefix]?.removeLast()
            if namespaces[prefix]?.isEmpty == true { namespaces.removeValue(forKey: prefix) }
        }

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            guard depth < 128, !Task.isCancelled else { parser.abortParsing(); return }
            depth += 1
            if depth == 1 {
                sawRoot = metadata.acceptsRoot(element, namespace: namespaceURI)
                if !sawRoot { parser.abortParsing() }
                rootNamespace = namespaceURI
                return
            }
            guard namespaceURI == rootNamespace else { return }
            switch metadata {
            case .relationships:
                guard depth == 2, element == "Relationship" else { return }
                guard let id = attributes["Id"], !id.isEmpty, relationships[id] == nil,
                      let type = attributes["Type"], let target = attributes["Target"],
                      relationships.count < 65_536 else {
                    parser.abortParsing(); return
                }
                relationships[id] = Relationship(type: PowerPointConverter.collapsedXMLURI(type),
                                                 target: target,
                                                 mode: attributes["TargetMode"],
                                                 order: relationships.count)
            case .workbook:
                if depth == 2 { inSheets = element == "sheets" }
                guard depth == 3, inSheets, element == "sheet" else { return }
                let ids = attributes.filter { key, _ in
                    guard key.hasSuffix(":id"), let uri = namespaces[String(key.dropLast(3))]?.last else { return false }
                    return SpreadsheetPackage.officeRelationshipNamespaces.contains(uri)
                }
                guard let name = attributes["name"], !name.isEmpty, ids.count == 1,
                      let id = ids.values.first, !id.isEmpty, sheets.count < 65_536,
                      sheetRelationshipIDs.insert(id).inserted else {
                    parser.abortParsing(); return
                }
                sheets.append((name, id))
            }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            if depth == 2 { inSheets = false }
            depth -= 1
        }
    }
}
