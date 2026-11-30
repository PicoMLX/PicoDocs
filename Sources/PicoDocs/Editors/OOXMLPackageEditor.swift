import Foundation
import ZIPFoundation

/// Writes amended parts and copies the remaining package entries.
enum OOXMLPackageEditor {
    static func replacing(
        _ replacements: [String: Data], in archive: Archive, original: Data, maximumPackageBytes: Int,
        unsupported: Error,
        entryIdentity: (String) -> String = { PowerPointPackage.canonicalPartPath($0).lowercased() }
    ) throws -> Data {
        guard !replacements.isEmpty else { return original }
        let expectedEntries = try entryCount(in: original, unsupported: unsupported)
        var writer = try OOXMLPackageWriter()
        var remaining = maximumPackageBytes
        var names = Set<String>()
        var written = 0
        for entry in archive {
            try Task.checkCancellation()
            guard names.insert(entryIdentity(entry.path)).inserted,
                  names.count <= expectedEntries else { throw PicoDocsError.fileCorrupted }
            let bytes: Data
            switch entry.type {
            case .symlink:
                throw PicoDocsError.fileCorrupted
            case .directory:
                guard entry.uncompressedSize == 0 else { throw PicoDocsError.fileCorrupted }
                bytes = Data()
            case .file:
                if let replacement = replacements[entry.path] {
                    bytes = replacement
                    written += 1
                } else {
                    guard let original = try ZIPEntryReader.read(archive, entry: entry, maxBytes: remaining),
                          UInt64(original.count) == entry.uncompressedSize,
                          original.crc32(checksum: 0) == entry.checksum else {
                        throw PicoDocsError.fileCorrupted
                    }
                    bytes = original
                }
            }
            guard bytes.count <= remaining else { throw unsupported }
            remaining -= bytes.count
            try writer.addData(entry.path, bytes, copying: entry)
        }
        guard names.count == expectedEntries, written == replacements.count else { throw PicoDocsError.fileCorrupted }
        return try writer.data()
    }

    /// A malformed central directory can cause ZIPFoundation's iterator to
    /// stop early. Check the number of entries before publishing edited bytes.
    static func entryCount(in data: Data, unsupported: Error) throws -> Int {
        let trailer = Array(data.suffix(22 + 65_535))
        guard trailer.count >= 22 else { throw PicoDocsError.fileCorrupted }
        func word(at index: Int) -> Int { Int(trailer[index]) | Int(trailer[index + 1]) << 8 }
        for index in stride(from: trailer.count - 22, through: 0, by: -1) {
            guard trailer[index..<index + 4].elementsEqual([0x50, 0x4B, 5, 6]),
                  index + 22 + word(at: index + 20) == trailer.count else { continue }
            let count = word(at: index + 10)
            guard word(at: index + 4) == 0, word(at: index + 6) == 0,
                  count != 65_535, count == word(at: index + 8) else { throw unsupported }
            return count
        }
        throw PicoDocsError.fileCorrupted
    }
}
