import Foundation
import ZIPFoundation

/// Resolves OCF and OPF resources for editing, with stricter admission than the importer.
struct EPUBEditingPackage {
    private struct Item {
        let id: String
        let href: String
        let mediaType: String
        let properties: [Substring]
    }

    private static let containerNamespace = "urn:oasis:names:tc:opendocument:xmlns:container"
    private static let opfNamespace = "http://www.idpf.org/2007/opf"
    private static let unsupported = EPUBTextEditor.EditError.unsupportedPublication
    static let maximumPackageBytes = 256 * 1024 * 1024
    static let maximumPartBytes = 8 * 1024 * 1024
    private static let maximumEntries = 16_384

    let archive: Archive
    let chapters: [EPUBTextEditor.Chapter]
    private let files: [String: Entry]

    init(_ data: Data) throws {
        try Task.checkCancellation()
        guard data.count <= Self.maximumPackageBytes else { throw Self.unsupported }
        guard Self.hasMimetypeHeader(data),
              let archive = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else {
            throw PicoDocsError.fileCorrupted
        }
        let expectedEntries = try OOXMLPackageEditor.entryCount(in: data, unsupported: Self.unsupported)
        guard expectedEntries <= Self.maximumEntries else { throw Self.unsupported }
        var names = Set<String>()
        var files: [String: Entry] = [:]
        var remaining = UInt64(Self.maximumPackageBytes)
        var remainingNameBytes = 8 * 1024 * 1024
        for entry in archive {
            try Task.checkCancellation()
            let path = entry.path
            guard !names.isEmpty || path == "mimetype",
                  names.insert(path).inserted, names.count <= expectedEntries,
                  entry.type != .symlink, entry.type != .directory || entry.uncompressedSize == 0 else {
                throw PicoDocsError.fileCorrupted
            }
            let pathBytes = path.utf8.count
            guard entry.uncompressedSize <= remaining, pathBytes <= remainingNameBytes else { throw Self.unsupported }
            remaining -= entry.uncompressedSize
            remainingNameBytes -= pathBytes
            if entry.type == .file { files[path] = entry }
        }
        guard names.count == expectedEntries, files["mimetype"]?.isCompressed == false,
              try Self.read("mimetype", in: archive, files: files, limit: 20) == Data("application/epub+zip".utf8) else {
            throw PicoDocsError.fileCorrupted
        }
        let protection = ["META-INF/encryption.xml", "META-INF/rights.xml", "META-INF/signatures.xml"]
        guard !protection.contains(where: { names.contains($0) }) else { throw Self.unsupported }

        let container = try Self.read("META-INF/container.xml", in: archive, files: files)
        let packagePath = try Self.packagePath(in: container)
        let opf = try Self.read(packagePath, in: archive, files: files)
        chapters = try Self.chapters(in: opf, packagePath: packagePath, files: files)
        self.archive = archive
        self.files = files
    }

    func read(_ path: String) throws -> Data {
        try Self.read(path, in: archive, files: files)
    }

    private static func read(
        _ path: String, in archive: Archive, files: [String: Entry], limit: Int = maximumPartBytes
    ) throws -> Data {
        guard let entry = files[path], entry.path.utf8.elementsEqual(path.utf8) else { throw PicoDocsError.fileCorrupted }
        guard entry.uncompressedSize <= UInt64(limit) else { throw unsupported }
        guard let bytes = try ZIPEntryReader.read(archive, entry: entry, maxBytes: limit),
              UInt64(bytes.count) == entry.uncompressedSize, bytes.crc32(checksum: 0) == entry.checksum else {
            throw PicoDocsError.fileCorrupted
        }
        return bytes
    }

    /// OCF gives the first ZIP local entry a fixed name, stored method, and no extra field.
    static func hasMimetypeHeader(_ data: Data) -> Bool {
        let header = Array(data.prefix(58))
        guard header.count == 58, header[0..<4].elementsEqual([0x50, 0x4B, 3, 4]),
              header[6] & 1 == 0, header[8] == 0, header[9] == 0,
              header[26..<30].elementsEqual([8, 0, 0, 0]) else { return false }
        return header[30...].elementsEqual("mimetypeapplication/epub+zip".utf8)
    }

    private static func packagePath(in data: Data) throws -> String {
        var path: String?
        try OOXMLSourceXML.scan(data, unsupported: unsupported, textElements: []) { element, ancestors, closing in
            guard !closing else { return }
            if ancestors.isEmpty {
                guard element.name == "container", element.namespace == containerNamespace,
                      element.attributes["version"] == "1.0" else { throw unsupported }
            }
            guard element.name == "rootfile", element.namespace == containerNamespace, ancestors.count == 2,
                  ancestors[1].name == "rootfiles", ancestors[1].namespace == containerNamespace else { return }
            guard path == nil else { throw unsupported }
            guard element.attributes["media-type"] == "application/oebps-package+xml",
                  let value = element.attributes["full-path"],
                  let resolved = resolvePath(value, relativeTo: "") else { throw PicoDocsError.fileCorrupted }
            path = resolved
        }
        guard let path else { throw PicoDocsError.fileCorrupted }
        return path
    }

    private static func chapters(
        in data: Data, packagePath: String, files: [String: Entry]
    ) throws -> [EPUBTextEditor.Chapter] {
        var manifest: [String: Item] = [:]
        var spine: [(id: String, primary: Bool)] = []
        var sections = Set<String>()
        try OOXMLSourceXML.scan(data, unsupported: unsupported, textElements: []) { element, ancestors, closing in
            guard !closing else { return }
            if ancestors.isEmpty {
                guard element.name == "package", element.namespace == opfNamespace,
                      element.attributes["version"] == "3.0" else {
                    throw unsupported
                }
            }
            guard element.namespace == opfNamespace else { return }
            if ancestors.count == 1, ["manifest", "spine"].contains(element.name) {
                guard sections.insert(element.name).inserted,
                      element.attributes["xml:base"] == nil,
                      ancestors[0].attributes["xml:base"] == nil else { throw unsupported }
            }
            guard ancestors.count == 2, ancestors[1].namespace == opfNamespace else { return }
            switch (ancestors[1].name, element.name) {
            case ("manifest", "item"):
                guard let id = element.attributes["id"], !id.isEmpty,
                      let href = element.attributes["href"], !href.isEmpty,
                      let type = element.attributes["media-type"], manifest[id] == nil else {
                    throw PicoDocsError.fileCorrupted
                }
                guard manifest.count < maximumEntries, element.attributes["xml:base"] == nil else { throw unsupported }
                let properties = element.attributes["properties", default: ""].split(whereSeparator: \.isWhitespace)
                manifest[id] = Item(id: id, href: href, mediaType: type, properties: properties)
            case ("spine", "itemref"):
                guard let id = element.attributes["idref"], !id.isEmpty else { throw PicoDocsError.fileCorrupted }
                guard spine.count < maximumEntries else { throw unsupported }
                spine.append((id, element.attributes["linear"] != "no"))
            default: break
            }
        }
        guard sections.count == 2, !spine.isEmpty else { throw PicoDocsError.fileCorrupted }
        let directory = packagePath.split(separator: "/").dropLast().joined(separator: "/")
        var manifestPaths: [String: Int] = [:]
        for item in manifest.values {
            try Task.checkCancellation()
            if let path = resolvePath(item.href, relativeTo: directory), files[path] != nil {
                manifestPaths[path, default: 0] += 1
            }
        }
        var spineIDs = Set<String>()
        return try spine.enumerated().compactMap { index, reference in
            try Task.checkCancellation()
            guard spineIDs.insert(reference.id).inserted else { throw unsupported }
            guard let item = manifest[reference.id], item.id.utf8.elementsEqual(reference.id.utf8) else {
                throw PicoDocsError.fileCorrupted
            }
            guard reference.primary, item.mediaType == "application/xhtml+xml",
                  !item.properties.contains("nav"), !item.properties.contains("scripted") else { return nil }
            guard let path = resolvePath(item.href, relativeTo: directory), path != packagePath,
                  let entry = files[path], entry.path.utf8.elementsEqual(path.utf8) else {
                throw PicoDocsError.fileCorrupted
            }
            guard manifestPaths[path] == 1 else { throw unsupported }
            return .init(spineNumber: index + 1, idref: reference.id, path: path)
        }
    }

    /// A local EPUB content URL is resolved against the OPF directory, with no
    /// navigation beyond the archive root or percent-encoded path separators.
    private static func resolvePath(_ href: String, relativeTo directory: String) -> String? {
        guard href.utf8.count <= 4096, !href.contains("?"), !href.contains("#") else { return nil }
        var components = directory.split(separator: "/").map(String.init)
        for part in href.split(separator: "/", omittingEmptySubsequences: false) {
            guard let decoded = part.removingPercentEncoding, !decoded.isEmpty,
                  !decoded.utf8.contains(where: { $0 < 32 || $0 == 47 || $0 == 58 || $0 == 92 || $0 == 127 }) else {
                return nil
            }
            switch decoded {
            case ".": break
            case "..":
                guard !components.isEmpty else { return nil }
                components.removeLast()
            default: components.append(decoded)
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }
}
