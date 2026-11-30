#if !canImport(UniformTypeIdentifiers)
/// A format hint used on platforms without the system UTI registry.
/// Source suffixes and known MIME types complement PicoDocs' content detector.
public struct UTType: Hashable, Sendable {
    public let identifier: String
    private let ancestors: Set<String>

    public init(importedAs identifier: String, conformingTo parent: UTType? = nil) {
        self.init(identifier, parents: parent.map { [$0] } ?? [])
    }

    public init?(filenameExtension: String) {
        guard let sourceType = Self.sourceType(forFilenameExtension: filenameExtension) else { return nil }
        self = sourceType
    }

    public init?(mimeType: String) {
        let mime = mimeType.lowercased()
        switch mime {
        case "text/rtf": self = .rtf
        case "text/xml": self = .xml
        default:
            guard let type = Self.typesByMIME[mime] else { return nil }
            self = type
        }
    }

    public var preferredMIMEType: String? { Self.preferredMIMETypes[self] }

    private static let typesByMIME: [String: UTType] = [
        "application/octet-stream": .data,
        "application/zip": .zip,
        "application/epub+zip": .epub,
        "application/pdf": .pdf,
        "text/plain": .plainText,
        "application/rtf": .rtf,
        "application/xml": .xml,
        "text/html": .html,
        "application/xhtml+xml": .xhtml,
        "application/json": .json,
        "text/csv": .commaSeparatedText,
        "application/msword": .doc,
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document": .docx,
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": .xlsx,
        "application/vnd.openxmlformats-officedocument.presentationml.presentation": .pptx,
        "application/vnd.apple.pages": .pages,
        "application/x-iwork-pages-sffpages": .pagesSingleFile,
        "application/vnd.apple.keynote": .keynote,
        "application/x-iwork-keynote-sffkey": .keynoteSingleFile,
        "application/vnd.apple.numbers": .numbers,
        "application/x-iwork-numbers-sffnumbers": .numbersSingleFile,
    ]

    private static let preferredMIMETypes = Dictionary(
        uniqueKeysWithValues: typesByMIME.map { ($0.value, $0.key) }
    )

    public func conforms(to type: UTType) -> Bool {
        identifier == type.identifier || ancestors.contains(type.identifier)
    }

    public static func == (lhs: UTType, rhs: UTType) -> Bool {
        lhs.identifier == rhs.identifier
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(identifier)
    }

    private init(_ identifier: String, parents: [UTType] = []) {
        self.identifier = identifier
        var ancestors: Set<String> = []
        for parent in parents {
            ancestors.insert(parent.identifier)
            ancestors.formUnion(parent.ancestors)
        }
        self.ancestors = ancestors
    }

    public static let item = UTType("public.item")
    public static let content = UTType("public.content", parents: [.item])
    public static let data = UTType("public.data", parents: [.item])
    public static let directory = UTType("public.directory", parents: [.item])
    public static let folder = UTType("public.folder", parents: [.directory])
    public static let zip = UTType("public.zip-archive", parents: [.data])
    public static let epub = UTType("org.idpf.epub-container", parents: [.zip, .content])
    public static let pdf = UTType("com.adobe.pdf", parents: [.data, .content])
    public static let text = UTType("public.text", parents: [.data, .content])
    public static let plainText = UTType("public.plain-text", parents: [.text])
    public static let utf8PlainText = UTType("public.utf8-plain-text", parents: [.plainText])
    public static let rtf = UTType("public.rtf", parents: [.text])
    public static let rtfd = UTType("com.apple.rtfd", parents: [.directory, .content])
    public static let flatRTFD = UTType("com.apple.flat-rtfd", parents: [.data, .content])
    public static let xml = UTType("public.xml", parents: [.text])
    public static let html = UTType("public.html", parents: [.text])
    public static let json = UTType("public.json", parents: [.text])
    public static let spreadsheet = UTType("public.spreadsheet", parents: [.content])
    public static let commaSeparatedText = UTType("public.comma-separated-values-text", parents: [.plainText])
    public static let internetLocation = UTType("com.apple.internet-location", parents: [.data])
    public static let internetShortcut = UTType("com.microsoft.internet-shortcut", parents: [.data])
    public static let url = UTType("public.url", parents: [.data])
    public static let urlBookmarkData = UTType("com.apple.bookmark", parents: [.data])
    public static let sourceCode = UTType("public.source-code", parents: [.plainText])
    public static let objectiveCSource = UTType("public.objective-c-source", parents: [.sourceCode])
    public static let script = UTType("public.script", parents: [.sourceCode])
    public static let phpScript = UTType("public.php-script", parents: [.script])
    public static let perlScript = UTType("public.perl-script", parents: [.script])
    public static let shellScript = UTType("public.shell-script", parents: [.script])
    public static let javaScript = UTType("com.netscape.javascript-source", parents: [.script])
    public static let pythonScript = UTType("public.python-script", parents: [.script])
    public static let assemblyLanguageSource = UTType("public.assembly-source", parents: [.sourceCode])
    public static let emailMessage = UTType("public.email-message", parents: [.data, .content])
    public static let image = UTType("public.image", parents: [.data, .content])
    public static let audio = UTType("public.audio", parents: [.data, .content])
}
#endif
