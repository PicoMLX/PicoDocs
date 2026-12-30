# PicoDocs

A Swift package for importing and converting documents for Large Language Models (LLMs).

## Offline creation and editing

See [Authoring](docs/authoring.md) for the Swift and JSON APIs, local assets, slide layouts,
reports, spreadsheets and searchable PDF. Experimental writers create native Pages,
Numbers and Keynote files from blank starters bundled in the package. Keynote X
supports Markdown, structured slides and targeted edits for newer versions of Keynote. Use
`Authoring.capabilities` for runtime discovery. The format table below describes the
original converter and exporter APIs.

## Audience

Designed for chat clients and LLM server applications that utilize Retrieval-Augmented Generation ([RAG](https://blogs.nvidia.com/blog/what-is-retrieval-augmented-generation/)).

## Key Features

PicoDocs supports and processes a variety of document formats:
- **File Types**: PDF, ePub, DOCX, XLSX, PPTX, HTML, Markdown, Pages, Keynote, and more.
- **Text Output**: Render Markdown, HTML, XML, CSV, or plain text. The structured `ConverterResult` is also `Codable`.
- **In-place Editing**: Preserve formatting when changing supported DOCX and Pages text, Excel and Numbers cells, PowerPoint text runs, Keynote slide labels, and EPUB chapter text.
- **Content Cleanup**: Utilizes Readability to clean HTML content, enhancing focus on the main content similar to Safari's Reader View.
- **OCR**: On-device text recognition (Apple Vision) for standalone images and scanned / image-only PDF pages — no model bundle or cloud service. Enabled by default; toggle with `enableOCR`. An [optional MLX package](Extras/PicoDocsMLXOCR/README.md) is available for Apple silicon Macs.
- **Unicode Sanitization** *(opt-in)*: On request (`sanitizeUnicode: true`), cleans extracted text for LLM/RAG use — canonical (NFC) normalization, removal of invisible/control characters (zero-width, bidi, soft hyphen, BOM), and folding of Unicode whitespace/line separators to ASCII — while preserving visible typography (and ZWJ/ZWNJ joiners). Off by default while it post-processes generated Markdown; per-converter integration is planned.
- **Multiple Sources**: Reads local files and iCloud files.

## How It Works

There are two main steps: fetching and parsing.

### Fetching

Load local files, iCloud files, and HTTP(S) URLs. Directory contents can be fetched as child documents.

### Parsing

Imports produce ordered sections with source information, such as chapters for EPUB, sheets for Excel and Numbers, and slides for PowerPoint and Keynote. `PicoDocument.parse()` stores Markdown sections in `exportedContent` by default. Pass a format such as `.html` or `.csv` to request a different rendering.

## Format support

| Format | Import | Generate a new file | Edit an existing file |
| --- | --- | --- | --- |
| DOCX | Yes | Yes | Exact text matches in the main document |
| XLSX | One section per worksheet | Yes | Addressed text and numeric literals |
| PPTX | Slides, tables, images, and speaker notes | Yes | Literal runs in slide titles and text shapes |
| Pages (iWork ’13+) | Yes | — | Limited main-body text replacements |
| Keynote (iWork ’13+) | Yes | — | Limited slide label replacements |
| Numbers (iWork ’13+) | Sheets and tables | — | Supported native cells |
| RTF | Yes | With AppKit or UIKit | — |
| PDF | With PDFKit. Scanned pages use Vision where available | — | — |
| Images | Text recognition with Vision | — | — |
| EPUB | Yes | — | Chapter text |
| HTML/XHTML, CSV, Markdown, plain text | Yes | — | — |

The package requires Swift 6.0 and declares macOS 14, iOS 17, tvOS 17, and visionOS 2 as its minimum deployment targets. CI also builds and tests the package on Ubuntu with Swift 6.3. Platform frameworks determine which converters and writers are available.

## Installation

Add PicoDocs 0.3.0 to your Swift package dependencies:

```swift
dependencies: [
    .package(url: "https://github.com/PicoMLX/PicoDocs.git", .upToNextMinor(from: "0.3.0"))
]
```

Add the `PicoDocs` product to your target's dependencies. To try development changes, use `branch: "main"`.

## Code Example

```swift
let url = URL(string: "https://electrek.co/2025/01/14/top-10-best-selling-evs-us-2024/")!
let doc = PicoDocument(url: url)
try await doc.fetch()
try await doc.parse()
print(doc.exportedContent?.joined(separator: "\n\n") ?? "")
```

## Choosing Vision OCR languages

PicoDocs uses the system Vision defaults when no languages are supplied. To opt
in to particular languages, check the identifiers supported by the current
Vision request and pass them in priority order. Each page uses one accurate
request with that language list. If Vision reports a compute failure, PicoDocs
can retry the same page once on an available CPU device. A blank result is a
success. Cancellation stops recovery, and if both attempts fail the caller
receives the original error.

Register the configured service for images and scanned PDFs on macOS.

```swift
if try VisionOCRService.supportedRecognitionLanguages().contains("ar-SA") {
    let ocr = VisionOCRService(recognitionLanguages: ["ar-SA"])
    let registry = DocumentConverterRegistry.default
        .registering(ImageOCRConverter(ocr: ocr), priority: -1)
        .registering(PDFConverter(ocr: ocr), priority: -1)
    let text = try await PicoDocsEngine.export(
        data: imageBytes, filename: "scan.tif", to: .plaintext, registry: registry
    )
}
```

The pinned Tesseract Arabic fixture verifies the `ar-SA` opt-in on systems that
support it. Default multilingual recognition and Hebrew coverage are tracked in
[#119](https://github.com/PicoMLX/PicoDocs/issues/119).

The [optional MLX backend](Extras/PicoDocsMLXOCR/README.md) infers the language
from the image. Its pinned 4-bit checkpoint read `العربي` from the Tesseract
Arabic fixture and produced Hebrew text with transcription errors on the Hebrew
fixture.

## Exporting (Markdown / LLM output → office files)

PicoDocs can also go the other way: turn LLM Markdown output (or a structured
`ConverterResult`) into a real office file via `PicoDocsEngine.write(...)`.

```swift
// From a Markdown string (e.g. an LLM response):
let docx = try PicoDocsEngine.write(markdown: markdown, to: .docx)
let xlsx = try PicoDocsEngine.write(markdown: markdown, to: .xlsx)
let pptx = try PicoDocsEngine.write(markdown: markdown, to: .pptx)
let rtf  = try PicoDocsEngine.write(markdown: markdown, to: .rtf)   // Apple platforms

// From a structured result (e.g. round-tripping an imported document):
let data = try PicoDocsEngine.write(result, to: .docx)
```

Notes:
- **DOCX/XLSX/PPTX** writers generate OOXML (ZIP + XML). **RTF** uses `NSAttributedString` through AppKit or UIKit. RTF title and author metadata require AppKit.
- For native files, use the experimental [Authoring API](docs/authoring.md#new-native-packages-without-caller-templates-experimental). For rich content and broader interoperability, generate DOCX, XLSX or PPTX.
- Custom or additional writers can be registered via `DocumentExporterRegistry`,
  mirroring `DocumentConverterRegistry` on the import side.

## Editing in place (LLM find/replace, formatting preserved)

For existing DOCX and Pages documents,
`PicoDocsEngine.applyEdits(...)` makes surgical edits to the original file. Only
the matched text changes; styles, images and structure stay as they were. That
avoids both the lost formatting and the silent rewording you get from "convert
the whole document, let the model regenerate it, write a new file".

Edits are exact-match find/replace, so the model can only change text it quotes
verbatim. Anything that doesn't match exactly and unambiguously is rejected
rather than guessed at.

```swift
// 1. Show the model the exact text to quote from. Use this, not the Markdown
//    export: it's the string the editor searches, so a verbatim quote matches.
let text = try await PicoDocsEngine.editableText(for: docx, filename: "report.docx")

// 2. Apply the model's edits. The result is a .docx with its formatting intact.
let result = try await PicoDocsEngine.applyEdits([
    TextEdit(find: "Q3 revenue was $4.2M", replace: "Q3 revenue was $4.8M"),
    TextEdit(find: "DRAFT", replace: "FINAL", replaceAll: true),
], to: docx, filename: "report.docx")
// result.data: the edited file. result.applied: replacements per edit, e.g. [1, 3].
```

Notes:
- **Pages** supports exact replacements in the main body of a flat `.pages` ZIP with loose `Index/*.iwa` components. Both strings must be printable ASCII of equal length within a single editable text field. This keeps native style and attachment offsets valid. The editor rejects body text with tracked changes. Editing operates on the supplied file bytes without Pages or an MCP connection. Thumbnails are copied from the original package.
- Exact matching limits *where and how much* changes. It does not check that the
  replacement is correct; that stays the caller's job.
- A batch is all-or-nothing, and its edits may not overlap.
- A **DOCX** edit is rejected
  (`PicoDocsError.editCrossesBoundary`) if it spans a paragraph, tab or line
  break, touches a hyperlink, field, content control or tracked change, or adds a
  tab or line break. The error messages are written so a model can correct its
  next attempt.
- For **DOCX**, only `word/document.xml` is rewritten. Every other part of the package is copied
  through byte for byte. Headers, footers, footnotes and text boxes aren't
  editable yet.

### PowerPoint text runs

`PowerPointTextEditor.textRuns(in:)` returns exact text snapshots with native slide and shape IDs and the paragraph and run positions. Keep the snapshot when applying an edit so the library can detect stale text.

```swift
let editor = PowerPointTextEditor()
let runs = try editor.textRuns(in: presentation)
if let title = runs.first(where: { $0.slideNumber == 2 && $0.text == "Forecast" }) {
    let revised = try editor.applyEdits([
        .init(run: title, replacement: "Revised forecast"),
    ], to: presentation)
}
```

Each replacement covers one complete literal run in a top-level title or text shape in a UTF-8 Transitional or Strict OOXML slide. Batches of up to 256 edits are atomic. Edits preserve the run's formatting and the content of unrelated package parts. Grouped or inherited shapes, fields, direct or inherited hyperlinks, locked shapes, and signed or edit-restricted decks require a separate editing workflow. Use single-line replacement text within a run.

### Keynote labels and Numbers lookup

For eligible flat Keynote files with loose `Index/*.iwa` components, `KeynoteTextEditor.textObjects(in:)` lists supported labels with their slide and object IDs. Pass one of those objects and the original file bytes to `replacingText(in:with:in:)`. The editor checks the original label and accepts whole, single-run printable ASCII replacements of equal length. Existing previews are copied.

`NumbersCellReader(data:)` lists tables with their sheet and table IDs. Its `text(sheetID:modelID:row:column:)` method looks up supported inline text using one-based coordinates.

### Numbers cells

Use `NumbersCellEditor` with the sheet and table IDs returned by `tables(in:)` and one-based row and column coordinates. Each edit supplies the expected literal, and a batch of up to 256 edits validates against the original workbook before returning any changed bytes.

```swift
let editor = NumbersCellEditor()
if let table = try editor.tables(in: workbook).first(where: { $0.name == "Forecast" }) {
    let address = NumbersCellEditor.Address(sheetID: table.sheetID, modelID: table.modelID, row: 2, column: 2)
    let oldValue = try editor.value(at: address, in: workbook)
    let revised = try editor.applyEdits([
        .init(address: address, expected: .number(12.25), replacement: .number(18.75)),
    ], to: workbook)
    try revised.write(to: outputURL, options: .atomic)
}
```

The editor supports directly placed tables in flat Numbers ZIP packages with loose IWA components. It writes finite Decimal128 numeric literals through Foundation `Decimal` and nonempty UTF-8 text up to 32,768 bytes for plain-text entries. When cells share one string key, the editor redirects the selected cell to a matching key or allocates one for its replacement. It requires a modern version 5 cell with a blank legacy record. Formula cells, rich text, controls, and other storage layouts require a different editing workflow.

Edits retain display formats and formula definitions. Numbers 16.0 recalculated a dependent formula when reopening the edited fixture. When a changed header supplied a formula label, Numbers displayed the underlying cell address. Data-only readers use the stored formula results until a spreadsheet application recalculates the workbook.

### Excel cells

Use `XLSXCellEditor` with an exact worksheet name and an A1 address. Each edit supplies the expected original value. The editor validates the entire batch of up to 256 edits before producing the new workbook bytes.

```swift
let editor = XLSXCellEditor()
let address = XLSXCellEditor.Address(sheetName: "Forecast", cell: "B2")
let previous = try editor.value(at: address, in: workbook)
let revised = try editor.applyEdits([
    .init(address: address, expected: .number(42), replacement: .number(48)),
], to: workbook)
```

The editor supports finite numeric literals and plain inline or shared text in UTF-8 Transitional and Strict OOXML parts. A replacement uses the same value type. Edits preserve cell-level formatting and formula expressions. A shared-text edit changes the chosen cell alone, using inline text for the replacement.

Formula cells, rich text, protected sheets, merged ranges, signed workbooks, and other specialized storage require a different editing workflow. Automatic calculation workbooks request recalculation on open. For manual calculation workbooks, use the spreadsheet application's calculation command. Data-only readers will see the previous cached formula results until the workbook recalculates.

### EPUB chapter text

Use `EPUBTextEditor` to read primary XHTML spine items and select a text span within one chapter. Chapter identity includes its one-based spine position, manifest ID, and path. The position can include front matter such as a title page. Keep the returned span as the expected snapshot and pass a literal `TextEdit` within that span.

```swift
let editor = EPUBTextEditor()
let chapters = try editor.chapters(in: book)
if let chapter = chapters.first(where: { $0.spineNumber == 2 }) {
    let spans = try editor.textSpans(in: chapter, of: book)
    if let span = spans.first(where: { $0.text == "Record the blue marker before dusk." }) {
        let result = try editor.applyEdits([
            .init(span: span, textEdit: .init(find: "blue marker", replace: "amber marker")),
        ], to: book)
        try result.data.write(to: outputURL, options: .atomic)
    }
}
```

The editor supports conforming single-rendition EPUB 3 ZIP packages with UTF-8 OPF and XHTML, including XHTML with the simple HTML doctype. It edits literal leaf text in supported elements such as paragraphs, headings, and inline emphasis. Links and their labels, navigation, hidden or noneditable elements, scripted chapters, and text across markup boundaries are outside this editing API. ZIP64, other document types or entity declarations, and encrypted, rights-managed, or signed publications require a different workflow.

Each batch admits up to 256 edits with one edit per span. A span holds up to 64 KiB of UTF-8 text. The expected snapshot and passage must both match. Use `replaceAll: true` to edit every literal match within the selected span. The result includes the match count for each edit. Edits preserve surrounding XHTML and the contents and order of other package entries, including the spine, navigation, stylesheets, images, and the first stored `mimetype` entry.

## Migration from 0.1.2

- Add `try` to calls to `PicoDocument.fetch()` and `parse()`. Both methods now propagate errors and set the document status to `.failed`. The `.inProgress(fraction:)` status carries a `Double` between 0 and 1.
- Replace direct `PDFParser` and `EPUBParser` calls with `PicoDocsEngine.convert(data:filename:)`. Use `ConverterResult` and `DocumentSection` in place of `ParsedDocument`. Implement `DocumentConverter` and register it in `DocumentConverterRegistry` to add a custom converter.

## Setup for Apps

### Info.plist Configuration
Add necessary import identifiers to your `Info.plist`.

For sandboxed apps:

### Networking Permissions
Enable `Outgoing Connections (client)` for network access.

### File Access
Ensure the `User Selected Files` capability is set to `read-only` or `read/write`.

Refer to the [example app](PicoDocsExample/) for detailed guidance.

## Apps Using PicoDocs

- **Pico AI Studio**
- **Pico AI Homelab** (coming soon)

Create a PR to include your app here.

## Known Limitations

- **iWork tables**: Tables are reconstructed as Markdown grids — placed inline at their original position in Pages, and with the slide that contains them in Keynote. Text, date/time, Boolean, number, and formula-result cells are decoded. Number, currency and percentage formats are applied (for example `62%` or `$1,234.50`) without rounding away stored digits; other display formats keep the stored value. Formula-error cells without decoded error details render as `#ERROR!`; duration cells currently render as empty.

## License

PicoDocs is released under the MIT license.

Brought to you by Starling Protocol, Inc., creators of Pico AI Homelab, Pico AI Studio, and Flux AI Studio.
