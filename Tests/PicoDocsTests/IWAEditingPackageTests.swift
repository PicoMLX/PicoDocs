import Foundation
import Testing
import ZIPFoundation
@testable import PicoDocs

struct IWAEditingPackageTests {
    @Test(arguments: [0, 1, 60, 61, 256, 257, 65_536, 65_537, 131_072])
    func literalFramesRoundTrip(_ length: Int) throws {
        let bytes = (0..<length).map { UInt8(truncatingIfNeeded: $0) }
        #expect(try Snappy.decompressIWA(Array(IWAEditingPackage.framed(bytes))) == bytes)
    }

    @Test func aChangedComponentPreservesAssetsAndMetadataBytes() throws {
        let original = try Fixture.data("sample", "pages")
        let package = try IWAEditingPackage(original)
        let path = "Index/Document.iwa"
        var stream = try package.stream(at: path)
        let token = try #require(Data(stream).range(of: Data("END_OF_PAGES_IMPORT_FIXTURE".utf8)))
        stream.replaceSubrange(token, with: "END_OF_PAGES_EXPORT_FIXTURE".utf8)
        let edited = try package.replacingStreams([path: stream])
        let before = try Archive(data: original, accessMode: .read, pathEncoding: nil)
        let after = try Archive(data: edited, accessMode: .read, pathEncoding: nil)
        #expect(before.map(\.path) == after.map(\.path))
        #expect(before.map(\.isCompressed) == after.map(\.isCompressed))
        for (source, result) in zip(before, after) where source.path != path {
            #expect(try ZIPEntryReader.read(before, entry: source) == ZIPEntryReader.read(after, entry: result))
        }
        #expect(try IWAEditingPackage(edited).stream(at: path) == stream)
    }

    @Test func aChangedDeflatedComponentKeepsItsCompressionMethod() throws {
        let path = "Index/Document.iwa"
        let bytes = try IWAEditingPackage.framed([1])
        let original = try Archive(data: Data(), accessMode: .create, pathEncoding: nil)
        try original.addEntry(with: path, type: .file, uncompressedSize: Int64(bytes.count),
                              compressionMethod: .deflate) { position, size in
            bytes.subdata(in: Int(position)..<(Int(position) + size))
        }
        let package = try IWAEditingPackage(#require(original.data))
        let edited = try package.replacingStreams([path: [2]])
        let after = try Archive(data: edited, accessMode: .read, pathEncoding: nil)
        #expect(after[path]?.isCompressed == true)
        #expect(try IWAEditingPackage(edited).stream(at: path) == [2])
    }

    @Test func rejectsAmbiguousAndTruncatedArchives() throws {
        typealias Builder = PagesConverterTests
        let component = (name: "Index/Document.iwa", data: Builder.snappyFrame([1]))
        #expect(throws: PicoDocsError.fileCorrupted) { try IWAEditingPackage(Builder.makeZip([component, component])) }
        #expect(throws: PicoDocsError.documentTypeNotSupported) {
            try IWAEditingPackage(Builder.makeZip([component, ("Index.zip", [])]))
        }
        var misleading = Builder.makeZip([component])
        // Two declared entries and only one readable central-directory record.
        misleading[misleading.count - 14] = 2
        misleading[misleading.count - 12] = 2
        #expect(throws: PicoDocsError.fileCorrupted) { try IWAEditingPackage(misleading) }
    }

    @Test func editParserRequiresACompleteEnvelopeAndPreservesAbsoluteOffsets() throws {
        typealias Builder = PagesConverterTests
        let payload = Builder.lengthField(3, Array("note".utf8))
        let bytes = Builder.makeIWAStream(objects: [(42, 2001, payload, [8, 9])])
        let object = try #require(IWAEditWire.objects(in: bytes).first)
        #expect(object.identifier == 42 && object.type == 2001 && object.references == [8, 9])
        let field = try #require(IWAEditWire.fields(in: bytes, range: object.payload).first)
        #expect(Array(bytes[field.value]) == Array("note".utf8))
        for incomplete in [Array(bytes.dropLast()), bytes + [128], Array(repeating: UInt8(255), count: 10)] {
            #expect(throws: PicoDocsError.fileCorrupted) { try IWAEditWire.objects(in: incomplete) }
        }
    }
}
