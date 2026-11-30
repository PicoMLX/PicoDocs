//
//  PicoDocumentTests.swift
//  PicoDocsTests
//
//  The observable document model: identity, ownership, and re-fetching.
//

import Foundation
import Testing
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
@testable import PicoDocs

@Suite("PicoDocument")
@MainActor
struct PicoDocumentTests {

    /// A fresh temporary directory holding `files` (name → contents).
    private func makeDirectory(_ files: [String: String]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PicoDocumentTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, contents) in files {
            try Data(contents.utf8).write(to: directory.appendingPathComponent(name))
        }
        return directory
    }

    @Test("Documents equal by URL hash equally")
    func hashMatchesEquality() {
        let url = URL(fileURLWithPath: "/tmp/report.txt")
        let a = PicoDocument(url: url)
        let b = PicoDocument(url: url)
        #expect(a == b)
        #expect(a.hashValue == b.hashValue)
        #expect(Set([a, b]).count == 1)
    }

    @Test("A child doesn't keep its parent alive")
    func parentIsWeak() {
        weak var weakParent: PicoDocument?
        var child: PicoDocument?
        do {
            let parent = PicoDocument(url: URL(fileURLWithPath: "/tmp/folder", isDirectory: true))
            child = PicoDocument(url: URL(fileURLWithPath: "/tmp/folder/a.txt"), parent: parent)
            weakParent = parent
            #expect(child?.parent === parent)
        }
        #expect(weakParent == nil)
        #expect(child?.parent == nil)
    }

    @Test("Re-fetching a folder doesn't duplicate its children")
    func refetchKeepsChildrenUnique() async throws {
        let directory = try makeDirectory(["a.txt": "alpha", "b.txt": "beta"])
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = PicoDocument(url: directory)

        try await folder.fetch()
        #expect(folder.children?.count == 2)

        try Data("gamma".utf8).write(to: directory.appendingPathComponent("c.txt"))
        try await folder.fetch()
        let names = folder.children?.map(\.filename).sorted()
        #expect(names == ["a.txt", "b.txt", "c.txt"])
        #expect(folder.children?.allSatisfy { $0.parent === folder } == true)
    }

    @Test("An extensionless CSV MIME hint survives direct conversion and document parsing")
    func extensionlessCSVRetainsItsMIMEHint() async throws {
        let data = Data("Name,Value\nCoffee,3".utf8)
        let url = try #require(URL(string: "https://example.test/report"))

        let direct = try await PicoDocsEngine.convert(data: data, mimeType: "text/csv; charset=utf-8", url: url)
        #expect(direct.sections.first?.kind == .table)

        // Mirror WebFetcher, which passes on the response's MIME-derived type.
        let responseType = try #require(UTType(mimeType: "text/csv"))
        #expect(responseType.preferredMIMEType == "text/csv")
        let document = PicoDocument(url: url, utType: responseType)
        document.originalContent = data
        try await document.parse()
        let markdown = try #require(document.exportedContent?.first)
        #expect(markdown.contains("| Coffee | 3 |"))
    }

    @Test("Generic text MIME hints retain plaintext without hiding a CSV filename")
    func genericTextMIMEHonorsSpecificExtensions() async throws {
        let data = Data("Name,Value\nCoffee,3".utf8)
        let raw = try await PicoDocsEngine.convert(data: data, mimeType: "text/plain")
        #expect(raw.sections.first?.kind == .body)
        #expect(raw.markdown() == "Name,Value\nCoffee,3")

        let named = try await PicoDocsEngine.convert(data: data, filename: "report.csv", mimeType: "text/plain")
        #expect(named.sections.first?.kind == .table)
    }

    @Test("Embedded HTML remains literal inside a source file", arguments: [
        ("template.py", #"page = "<html><body>Hello</body></html>""#),
        ("template.js", #"const page = "<html><body>Hello</body></html>";"#),
        ("template.swift", #"let page = "<html><body>Hello</body></html>""#),
    ])
    func sourceFilesRetainLiteralMarkup(_ filename: String, source: String) async throws {
        let result = try await PicoDocsEngine.convert(data: Data(source.utf8), filename: filename)
        #expect(result.markdown() == source)
    }
}
