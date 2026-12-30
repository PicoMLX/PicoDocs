import Foundation
import SwiftSoup
import ZIPFoundation

/// An independently addressable literal run in a slide's own shape tree.
public struct PowerPointTextRun: Codable, Equatable, Sendable {
    public let slideID: UInt32
    public let slideNumber: Int
    public let shapeID: UInt32
    public let shapeName: String
    public let paragraphNumber: Int
    public let runNumber: Int
    public let text: String
}

/// Replaces whole literal text runs in existing PowerPoint slides.
public struct PowerPointTextEditor: Sendable {
    public struct Edit: Sendable {
        public let run: PowerPointTextRun
        public let replacement: String

        public init(run: PowerPointTextRun, replacement: String) {
            self.run = run
            self.replacement = replacement
        }
    }

    public enum EditError: Error, Equatable {
        case staleRun
        case duplicateRun
        case unsupportedReplacement
        case unsupportedPresentation
    }

    private static let maximumSlideBytes = 32 * 1024 * 1024
    private static let maximumPackageBytes = 256 * 1024 * 1024

    public init() {}

    /// Returns supported runs in slide, shape, paragraph, and run order.
    /// All numbers other than native IDs are one-based.
    public func textRuns(in data: Data) throws -> [PowerPointTextRun] {
        try runs(in: data, requireEditable: false)
    }

    func runs(in data: Data, requireEditable: Bool) throws -> [PowerPointTextRun] {
        var deck = try Deck(data)
        guard !requireEditable || !deck.isProtected else { throw EditError.unsupportedPresentation }
        var remaining = 32 * 1024 * 1024
        var result: [PowerPointTextRun] = []
        for slide in deck.slides {
            for target in try deck.text(of: slide).targets {
                let bytes = target.run.text.utf8.count + target.run.shapeName.utf8.count + 128
                guard bytes <= remaining else { throw PicoDocsError.parsingError }
                remaining -= bytes
                result.append(target.run)
            }
        }
        return result
    }

    /// Uses the supplied snapshots to check every run before producing output.
    public func applyEdits(_ edits: [Edit], to data: Data) throws -> Data {
        try Task.checkCancellation()
        guard !edits.isEmpty else { return data }
        guard edits.count <= 256 else { throw EditError.unsupportedReplacement }
        var deck = try Deck(data)
        guard !deck.isProtected else { throw EditError.unsupportedPresentation }
        var bySlide: [UInt32: [Edit]] = [:]
        var seen = Set<RunAddress>()
        for edit in edits {
            guard seen.insert(RunAddress(edit.run)).inserted else { throw EditError.duplicateRun }
            guard edit.replacement.utf16.count <= 32_767, edit.replacement.unicodeScalars.allSatisfy({
                OOXMLPackageWriter.isValidXMLScalar($0) && $0 != "\r" && $0 != "\n" && $0 != "\t"
            }) else { throw EditError.unsupportedReplacement }
            bySlide[edit.run.slideID, default: []].append(edit)
        }

        var parts: [String: Data] = [:]
        for slide in deck.slides {
            guard let slideEdits = bySlide.removeValue(forKey: slide.id) else { continue }
            let source = try deck.text(of: slide)
            let targets = Dictionary(uniqueKeysWithValues: source.targets.map { (RunAddress($0.run), $0) })
            var splices: [OOXMLSourceXML.Splice] = []
            for edit in slideEdits {
                try Task.checkCancellation()
                guard let target = targets[RunAddress(edit.run)], target.run == edit.run,
                      target.run.text.utf8.elementsEqual(edit.run.text.utf8) else { throw EditError.staleRun }
                guard !target.run.text.utf8.elementsEqual(edit.replacement.utf8) else { continue }
                splices.append(.init(range: target.element.body, replacement: OOXMLPackageWriter.escape(edit.replacement)))
                if edit.replacement.first?.isWhitespace == true || edit.replacement.last?.isWhitespace == true {
                    if let attribute = OOXMLSourceXML.attribute("xml:space", on: target.element, in: source.bytes) {
                        splices.append(.init(range: attribute, replacement: "preserve"))
                    } else {
                        let point = target.element.opening.upperBound - 1
                        splices.append(.init(range: point..<point, replacement: " xml:space=\"preserve\""))
                    }
                }
            }
            if !splices.isEmpty {
                parts[slide.path] = try OOXMLSourceXML.applying(splices, to: source.bytes, maximumBytes: Self.maximumSlideBytes)
            }
        }
        guard bySlide.isEmpty else { throw EditError.staleRun }
        return try OOXMLPackageEditor.replacing(parts, in: deck.package.archive, original: data,
                                                maximumPackageBytes: Self.maximumPackageBytes,
                                                unsupported: EditError.unsupportedPresentation)
    }

    private struct RunAddress: Hashable {
        let slide: UInt32
        let shape: UInt32
        let paragraph: Int
        let run: Int

        init(_ snapshot: PowerPointTextRun) {
            slide = snapshot.slideID
            shape = snapshot.shapeID
            paragraph = snapshot.paragraphNumber
            run = snapshot.runNumber
        }
    }

    struct Deck {
        struct Slide {
            let id: UInt32
            let number: Int
            let path: String
        }

        let package: PowerPointPackage
        let slides: [Slide]
        let isProtected: Bool
        private let textStyle: Element?
        private let xmlBudget = PowerPointXML.Budget()
        private var parts: PowerPointConverter.PartCache

        init(_ data: Data) throws {
            try Task.checkCancellation()
            guard data.count <= maximumPackageBytes else { throw EditError.unsupportedPresentation }
            guard let archive = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else {
                throw PicoDocsError.fileCorrupted
            }
            let package = PowerPointPackage(archive: archive)
            self.package = package
            let rootLinks = PowerPointConverter.relationships(package, forPart: "")
            let presentations = rootLinks.values.filter { $0.isType("/officeDocument") }
            try package.check()
            guard presentations.count == 1, let presentation = presentations.first, !presentation.external else {
                throw PicoDocsError.fileCorrupted
            }
            let path = PowerPointConverter.resolvePartPath(presentation.target, relativeTo: "")
            let document = PowerPointConverter.xml(package, path: path, maximumBytes: 8 * 1024 * 1024)
            try package.check()
            guard let document, let root = document.children().first(), root.tagName().lowercased() == "p:presentation" else {
                throw EditError.unsupportedPresentation
            }
            let slidePaths = try PowerPointConverter.slidePaths(document, archive: package, presentationPath: path)
            let children = PowerPointConverter.selectedChildren(in: root)
            textStyle = children.first { $0.tagName().lowercased() == "p:defaulttextstyle" }
            parts = PowerPointConverter.PartCache(archive: package, budget: xmlBudget)
            parts.styles.register(document)
            let list = children.first { $0.tagName().lowercased() == "p:sldidlst" }
            let identifiers = list.map {
                PowerPointConverter.selectedChildren(in: $0).filter { $0.tagName().lowercased() == "p:sldid" }
            } ?? []
            guard identifiers.count == slidePaths.count else { throw PicoDocsError.fileCorrupted }
            var ids = Set<UInt32>(), paths = Set<String>()
            slides = try zip(identifiers, slidePaths).enumerated().map { index, pair in
                let (element, path) = pair
                guard let id = UInt32(try element.attr("id")), id >= 256, ids.insert(id).inserted,
                      let entry = package.entry(path), entry.type == .file,
                      paths.insert(entry.path).inserted else { throw PicoDocsError.fileCorrupted }
                return Slide(id: id, number: index + 1, path: entry.path)
            }
            isProtected = children.contains { $0.tagName().lowercased() == "p:modifyverifier" }
                || rootLinks.values.contains {
                    $0.type == "http://schemas.openxmlformats.org/package/2006/relationships/digital-signature/origin"
                }
            try package.check()
        }

        mutating func text(of slide: Slide) throws -> PowerPointSlideText {
            let part = package.read(slide.path, maximumBytes: maximumSlideBytes)
            try package.check()
            guard let part, let document = PowerPointConverter.xml(part, archive: package, budget: xmlBudget) else {
                try package.check()
                throw PicoDocsError.fileCorrupted
            }
            let relationships = PowerPointConverter.relationships(package, forPart: slide.path)
            var context = PowerPointConverter.SlideContext(
                archive: package, partPath: slide.path, relationships: relationships, images: .init()
            )
            context.defaultTextStyle = textStyle
            context.placeholders = parts.placeholders
            context.styles = PowerPointConverter.StyleChildCache(shared: parts.styles)
            PowerPointConverter.configureTextInheritance(context: &context, parts: &parts)
            try package.check()
            let blocked = try PowerPointConverter.paragraphsWithDefaultLinks(in: document, context: context)
            return try PowerPointSlideText(part, slideID: slide.id, slideNumber: slide.number, blocked: blocked)
        }
    }
}
