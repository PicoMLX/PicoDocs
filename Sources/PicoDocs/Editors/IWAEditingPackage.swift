import Foundation
import ZIPFoundation

/// The flat ZIP form of an iWork file with loose Index/*.iwa components.
/// Require an unambiguous inventory before allowing an editor to rewrite it.
struct IWAEditingPackage {
    private let source: Data
    private let archive: Archive
    private let entries: [String: Entry]
    let paths: [String]
    let expandedBytes: Int

    static let maximumStreamBytes = 32 * 1024 * 1024
    private static let maximumPackageBytes = 256 * 1024 * 1024

    init(_ data: Data) throws {
        guard data.count <= Self.maximumPackageBytes else {
            throw PicoDocsError.fileCorrupted
        }
        let archive = try Archive(data: data, accessMode: .read, pathEncoding: nil)
        // ZIPFoundation's iterator ends at an unreadable entry. Compare its
        // inventory with the classic single-disk ZIP trailer before copying.
        let trailer = Array(data.suffix(22))
        guard trailer.count == 22, trailer.prefix(4).elementsEqual([0x50, 0x4B, 5, 6]),
              trailer[4..<8].allSatisfy({ $0 == 0 }), trailer[20...] == [0, 0] else {
            throw PicoDocsError.documentTypeNotSupported
        }
        let count = Int(trailer[10]) | Int(trailer[11]) << 8
        guard trailer[8..<10].elementsEqual(trailer[10..<12]) else { throw PicoDocsError.fileCorrupted }
        var budget = IWAComponentBudget()
        var remaining = Self.maximumPackageBytes
        var entries: [String: Entry] = [:]
        var paths: [String] = []
        for entry in archive {
            let path = entry.path
            try budget.scan(path)
            guard entries.updateValue(entry, forKey: path) == nil,
                  entry.type != .symlink,
                  entry.uncompressedSize <= UInt64(remaining) else { throw PicoDocsError.fileCorrupted }
            remaining -= Int(entry.uncompressedSize)
            if entry.type == .file, path.hasPrefix("Index/"), path.hasSuffix(".iwa") { paths.append(path) }
        }
        guard entries.count == count else { throw PicoDocsError.fileCorrupted }
        guard !paths.isEmpty, entries["Index.zip"] == nil else { throw PicoDocsError.documentTypeNotSupported }
        self.source = data
        self.archive = archive
        self.entries = entries
        self.paths = paths
        self.expandedBytes = Self.maximumPackageBytes - remaining
    }

    func stream(at path: String) throws -> [UInt8] {
        guard path.hasPrefix("Index/"), path.hasSuffix(".iwa"), let entry = entries[path], entry.type == .file else {
            throw PicoDocsError.fileCorrupted
        }
        let compressed = try checkedBytes(entry, limit: Self.maximumStreamBytes + 65_536)
        do {
            return try Snappy.decompressIWA(Array(compressed), maximumOutputBytes: Self.maximumStreamBytes)
        } catch is Snappy.SnappyError {
            throw PicoDocsError.fileCorrupted
        }
    }

    func replacingStreams(_ streams: [String: [UInt8]]) throws -> Data {
        guard !streams.isEmpty else { return source }
        guard Set(streams.keys).isSubset(of: Set(paths)) else { throw PicoDocsError.fileCorrupted }
        let output = try Archive(data: Data(), accessMode: .create, pathEncoding: nil)
        var remaining = Self.maximumPackageBytes
        for entry in archive {
            try Task.checkCancellation()
            let data: Data
            if let stream = streams[entry.path] {
                guard stream.count <= Self.maximumStreamBytes else { throw PicoDocsError.documentTypeNotSupported }
                data = try Self.framed(stream)
            } else {
                data = try checkedBytes(entry, limit: remaining)
            }
            guard data.count <= remaining else { throw PicoDocsError.documentTypeNotSupported }
            remaining -= data.count
            try output.addEntry(with: entry.path, type: entry.type, uncompressedSize: Int64(data.count),
                                modificationDate: entry.fileAttributes[.modificationDate] as? Date ?? Date(),
                                compressionMethod: entry.isCompressed ? .deflate : .none) { position, size in
                try Task.checkCancellation()
                let start = Int(position)
                return data.subdata(in: start..<min(start + size, data.count))
            }
        }
        guard let result = output.data else { throw PicoDocsError.fileCorrupted }
        return result
    }

    private func checkedBytes(_ entry: Entry, limit: Int) throws -> Data {
        guard let data = try ZIPEntryReader.read(archive, entry: entry, maxBytes: limit),
              UInt64(data.count) == entry.uncompressedSize, data.crc32(checksum: 0) == entry.checksum else {
            throw PicoDocsError.fileCorrupted
        }
        return data
    }

    /// Each block contains one literal. This is standard raw Snappy encoding
    /// inside iWork's framing.
    static func framed(_ stream: [UInt8]) throws -> Data {
        var data = Data()
        for start in stride(from: 0, to: stream.count, by: 65_536) {
            try Task.checkCancellation()
            let length = min(65_536, stream.count - start)
            var header: [UInt8] = []
            var n = length
            while n >= 128 {
                header.append(UInt8(n & 127) | 128)
                n >>= 7
            }
            header.append(UInt8(n))
            let last = length - 1
            if last < 60 {
                header.append(UInt8(last << 2))
            } else if last < 256 {
                header += [60 << 2, UInt8(last)]
            } else {
                header += [61 << 2, UInt8(truncatingIfNeeded: last), UInt8(last >> 8)]
            }
            let size = header.count + length
            data.append(contentsOf: [0, UInt8(truncatingIfNeeded: size), UInt8(truncatingIfNeeded: size >> 8), UInt8(size >> 16)])
            data.append(contentsOf: header)
            data.append(contentsOf: stream[start..<start + length])
        }
        return data
    }
}
