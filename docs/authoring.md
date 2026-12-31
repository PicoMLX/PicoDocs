# Offline authoring

## Baseline at a713bdb

| Format | Implemented | Partial | Missing or uncertain |
|---|---|---|---|
| PPTX | Markdown, links, lists, notes | Single layout, literal run edits | Rich layout, pictures, charts, native tables and slide operations |
| DOCX | Images, tables, lists, formatted replacement | Fixed document styles | Headers, footers, sections and insertion |
| XLSX | Multiple sheets, text and numeric edits | Recalculation on edit | Formula generation, formatting, charts, grid changes |
| PDF | Reading | Platform-dependent extraction | Creation |
| iWork | Reading and some Numbers literals | Equal-length ASCII edits for Pages and Keynote | Reliable creation of legacy IWA graphs |
| Keynote X | — | Apple beta interchange specification | Import fidelity |

## Editable presentations

Decode an `Authoring.Presentation` from this JSON or build the same value in Swift.

```json
{"slides":[{"title":"Annual cost","layout":"comparison","rows":[["Criterion","A","B"],["Price","$5","$7"],["Warranty","3 years","1 year"],["Delivery","June","July"]],"image":{"asset":"photo","fit":"cover"},"notes":"Confirm the quotes."}]}
```

```swift
let deck = try JSONDecoder().decode(Authoring.Presentation.self, from: json)
let file = try Authoring.pptx(deck, assets: ["photo": .init(png, alt: "Product")])
let simple = try Authoring.pptx(.init(markdown: "# Title\n\n## Details\n\n- One", theme: .coast))
```

The renderer uses a 960 × 540 point canvas with semantic layouts on a shared Office master. Choose title, section, closing, text, textImage, twoColumns (body and second), comparison, table or blank. Supply overlay shapes or an explicit picture frame in points. Cover crops around the center and contain preserves the entire picture. Use PNG or JPEG with upright pixels. Assets are header-checked, not fully decoded by the OOXML writer. Text is plain Unicode. The simple Markdown initializer flattens inline styles and lists. The existing Markdown exporter remains available for native list and hyperlink semantics.

Five additional layouts work in PPTX, Keynote X and slide PDFs. Each entry has a title and optional detail. Text and pictures remain editable in the presentation formats.

| Layout | Input |
|---|---|
| agenda | 2–5 entries, numbered automatically |
| metrics | 2–4 entries, each with a display value such as "42%" |
| timeline | 2–5 entries, with optional dates or phase labels in value |
| gallery | 2–3 entries, each with a local image key and an editable caption. Override automatic cropping with fit set to contain or cover |
| quote | Put the quotation in body and the attribution in title. An optional image fills the right column when fit is cover. |

```json
{"format":"pptx","presentation":{"slides":[{"title":"Pilot outcomes","layout":"metrics","entries":[{"title":"Time saved","value":"40 min","detail":"Per team each day"},{"title":"Adoption","value":"86%"}]},{"title":"Rollout","layout":"timeline","entries":[{"title":"Pilot","value":"June"},{"title":"Launch","value":"July"}]}]}}
```

For a complete five-slide example, set `PICODOCS_OFFICE_EXAMPLES` to an existing directory on macOS and run `swift test --filter AuthoringLayoutTests`. This replaces the Layouts files and example images in that directory.

Themes use six-digit RGB colors. Start from grove, coast or plum. Text fitting estimates wrap and rejects excessive content. Fonts and final line breaks depend on the viewer.

## PowerPoint edits

Use `PowerPointTextEditor().applying(_:to:assets:)` with a Codable `Authoring.SlideEdit`. Positions start at one. For text use the shape ID and paragraph number returned by `textRuns(in:)`. Quote one unambiguous phrase. Replacement redistributes characters among existing styled runs. Fields, line breaks and unsupported linked runs are boundaries.

Structural edits target conventional Transitional PPTX packages (standard paths and prefixes, UTF-8). Append uses the first layout in a 960 × 540 pt deck and grove styling. Duplicate creates independent notes and shares referenced media and charts. Replace picture redirects one blip and retains its frame and crop. Table edits require a single literal cell run. Replacing notes replaces the body formatting. Removal rejects incoming links, sections and custom shows. These operations are for editing, not redaction. Unused assets, previews and metadata can survive. Unsupported extensions are copied without interpreting their internal references. A transaction repacks the ZIP, preserving unchanged file contents.

## Reports and workbooks

```swift
let report = Authoring.Document([.heading("Results"), .paragraph("This **quarter**"),
    .list(["Orders", "Sales"]), .pageBreak, .image("plot")], header: "Finance", pageNumbers: true)
let docx = try Authoring.docx(report, assets: ["plot": .init(png)])
let edited = try Authoring.editWord(.append("Reviewed"), in: docx)

let costs = Authoring.Sheet("Costs", rows: [
    [.text("Unit"), .text("Price")],
    [.text("A"), .number(5, format: .currency)],
    [.text("B"), .formula("B2*2", cached: 10, format: .currency)]
], widths: [26, 18], frozenHeader: true, table: true, chart: .init("Price"))
let xlsx = try Authoring.xlsx(.init([costs]))
```

Use Document(markdown:) or Workbook(markdown:) for simple input. Each Markdown table becomes a sheet of literal text. Document paragraphs and headings accept inline Markdown. A horizontal rule starts a new page. Section breaks reuse the same page size, header and footer. WordEdit.replace delegates to WordEditor. Append inserts a normal paragraph before the final section properties.

GridEdit adds or removes rows and columns in a rectangular Sheet before formulas are added. For existing XLSX files use `Authoring.apply(.grid(sheet: "Data", change: .insertRow(2, [.text("A"), .number(3)])), to: bytes)`. This path supports ordered sparse and dense sheets with literals or supported local numeric formulas. Insert plain text, Boolean or numeric values. Existing cells keep their styles. References follow shifted cells, including absolute coordinates and other sheets. Inserting inside a range expands it and removing an interior item contracts it. Removing a referenced endpoint fails. Formula caches are recalculated. Simple worksheet filters, frozen first rows and column widths move with the grid. For native tables and charts see the supported subsets below. Workbooks with non-chart drawings, merged cells or specialized metadata are outside this path. Keep using XLSXCellEditor for literal edits to existing files. Cells support general, decimal, dollar currency, percent (fraction) and date (Excel 1900-system serial) formatting. Use calculated cells for local numeric evaluation or formula cells for explicit caches. Excel recalculates on open. Chart takes one-based label and value column indices, excluding the header. A Slide with a Plot uses a native chart with an embedded workbook.

## PDF on Apple platforms

Use `Authoring.pdf(document:assets:)` or `Authoring.pdf(presentation:assets:)` where CoreText, CoreGraphics and ImageIO are available. Reports use Letter paper, repeat table headers, paginate paragraphs and preserve explicit breaks. Slides use one landscape page each. Core Text draws selectable text. The renderer uses plain inline text and local fonts, so wrapping, styles and pagination can differ from Office. Vector charts support up to twelve values. Negative bars extend below a shared zero line and use the theme accent. Labels remain selectable, including small measurements in scientific notation. Oversize table rows and documents over 1,000 pages are rejected. No production renderer launches an application or resolves a URL.

## Apple formats

Apple describes [Keynote X](https://support.apple.com/guide/keynote/tana0d19882a/mac) as a beta interchange format. Its [public object model](https://github.com/apple/creator-studio-doc-format) and ZIP/JSON package make it a better target for offline slide creation than private IWA object graphs. No equivalent published Pages or Numbers interchange model was identified in [Apple's list of formats](https://support.apple.com/en-gb/105050).

* **Keynote X** uses the v1.0 package with JSON and embedded resources. Use `Authoring.keyx` and `editKeyx`. Boxes, backgrounds, notes and PNG/JPEG resources use Keynote objects. Table and chart creation remains experimental. Tables contain native rows and styled text cells. Plots use a native single-series column chart with an embedded data grid. Use KeynoteEdit.cell with one-based coordinates and expected text for a dense, unmerged literal table. Editing targets a unique substring inside a single text or text-run string. Structural edits target simple decks. JSON is serialized again with unknown keys retained. Avoid complex navigation, builds and shared identifiers. Append uses the default theme and requires 960 × 540.
* **Experimental legacy edits** are explicit. Use `KeynoteTextEditor(experimentalUnicode: true)` for isolated single-run labels and `PagesEditor.replacingSimpleBody` for a single-style, single-line body. These rewrite the relevant protobuf lengths and reject indexed runs away from zero. Existing strict APIs retain their original defaults. Previews are not regenerated. Use `NumbersCellEditor.replacingScalar` for simple v5 Boolean and date literals with blank legacy records. This was tested against synthetic storage, not an app-created fixture with those cell types. Keep originals.
* **Unsupported** operations include unrestricted body reflow, adding tables to existing Numbers files and writing native Numbers formulas. Use DOCX, XLSX and PPTX. No file extension substitution or installed application is involved.

## One entry point for a local model

See [Inspecting and editing Office files](office-adoption.md) for the paged JSON workflow, host responsibilities and rollout checks.

`Authoring.create(json:assets:)` decodes a Codable `Authoring.Request`. Supply one format and exactly one content field. The same API accepts Swift values. Use `Authoring.capabilities` to distinguish available creation, editing and experimental operations. The host owns file access. Supply bytes as an asset dictionary separately so model output never needs to contain base64. A standalone Markdown image such as `![Illustration](hero)` looks up the key `hero`. Use one per Markdown slide. No URL resolution is performed.

```json
{"format":"pptx","presentation":{"slides":[{"title":"Decision","layout":"comparison","rows":[["Metric","A","B"],["Cost","Low","High"]],"image":{"asset":"hero"}}]}}
```

```json
{"format":"docx","markdown":"# Memo\n\nA short **recommendation**."}
```

```json
{"format":"xlsx","workbook":{"sheets":[{"name":"Plan","rows":[[{"text":{"_0":"Units"}},{"text":{"_0":"Cost"}}],[{"number":{"_0":3}},{"formula":{"_0":"A2*5","cached":15,"format":"currency"}}]],"table":true}]}}
```

```json
{"format":"pdf","document":{"header":"Planning","pageNumbers":true,"blocks":[{"heading":{"_0":"Plan","level":1}},{"paragraph":{"_0":"First paragraph."}},{"image":{"_0":"hero"}}]}}
```

Encode edits as `Authoring.Edit`, then call `Authoring.apply(_:to:assets:)` with the current file bytes. For example, `{"pptx":{"_0":{"move":{"slide":3,"to":1}}}}`. Legacy iWork edits use native batches or the individual editors described above. Capture `Authoring.Failure` for validation, unsupported content, resource limits or stale values. Existing editor, archive and cancellation errors can also propagate. Never treat edited archives as sanitized files. An unchanged part can include external relationships or active content.

### Create and edit Keynote X slides

Use `keyx` for recipients who can import Apple's beta interchange format. For older versions, use PPTX. Both writers accept the same Markdown headings and local image keys. In `Authoring.Presentation(markdown:)`, level-one and level-two headings start slides. A horizontal rule also separates slides, including untitled slides. Fenced code remains literal.

```swift
let assets: Authoring.Assets = ["hero": .init(png, alt: "Demo workstation")]
let deck = try Authoring.create(.init(.keyx, .markdown("# Demo\n\n![Workstation](hero)")), assets: assets)
let updated = try Authoring.apply(
  .keyx(.replacePicture(slide: 1, number: 1, asset: "detail")), to: deck,
  assets: ["detail": .init(jpeg, alt: "Detail view")])
```

Image edits target 960 × 540 point slides. Use a one-based slide and picture number, counting only top-level pictures in slide order. Replacements scale proportionally inside the existing box or fill the existing rectangular mask with a centered crop. Supply alt text to update the description. Rotated geometry and custom masks are unsupported. A new picture requires a frame, for example `.picture(slide: 1, image: .init("badge", frame: .init(800, 400, 100, 80)))`. The writer adds a fresh resource so other slides using the original stay intact. Original media remains in the ZIP, so replacing an image cannot redact its bytes.

### Reproduce the examples on macOS

Set `PICODOCS_SAMPLE_DIRECTORY` to an existing output directory and run `swift test --filter AuthoringExample`. This opt-in test writes the Office, PDF, Keynote X and text samples, Decision.json and both PNG assets and replaces same-named files in that directory. The test draws its own two illustration assets and round-trips each Swift request through JSON before calling the public API. Prices are illustrative. The .keyx and .pptx samples use the same slide model. The library never writes to the sample directory itself.

### Experimental native templates

Provide an existing flat ZIP package as an asset. The output is a modified native package. Treat the input template as part of the delivered document, including metadata, hidden content and potentially stale previews. Keep originals. For a new file, use a document, workbook, presentation or Markdown request instead.

```json
{"format":"pages","nativeTemplate":{"asset":"brief","changes":[{"pages":{"find":"CLIENT_NAME","replacement":"株式会社ひかり"}}]}}
```

Use the same changes with `Authoring.apply(.native(changes), to: data)`. The batch runs sequentially on private copies and only returns a complete result. Use 1–32 changes of one kind, up to 128 MiB cumulative package size including ZIP expansion.

* Pages supports a unique, single-line phrase in a single-field body with recognized run tables. The replacement can grow, shrink or remove text inside a run. Later UTF-16 style and attachment indices shift with the edit. Smart fields, cross-run edits, tracked changes and unfamiliar layouts are rejected.
* Keynote uses slideID, drawableID and expected text from KeynoteTextEditor.textObjects. Replace an entire simple Unicode label. Layout and box dimensions stay fixed.
* Numbers selects sheet and table by name and existing cells by one-based row and column. Provide matching expected and replacement plain text, numbers or supported Booleans. Formula results in other cells may remain stale until recalculated.

Real fixtures exercise Unicode edits in Pages and Keynote and edits to a named table in Numbers. Structural round trips do not guarantee application fidelity.

### PDF page editing and comments

Where PDFKit is available, use `Authoring.apply(.pdf(.move(page: 3, to: 1)), to: bytes)`. All positions are one-based. Move uses the final page index. Duplicate inserts immediately after the original. Insert adds every page of a named PDF asset before the target position, with count + 1 for append. Remove must leave one page. Rotate accepts signed multiples of 90 degrees up to 270. Note adds a text annotation near the upper right of the unrotated crop box.

The editor checks page counts and bounds, caps files at 64 MiB and 1,000 pages, and rejects encrypted documents and catalogs with forms, permissions, open actions or portfolios. It reopens output after serialization. PDFKit rewrites the file and may change navigation, metadata and unsupported objects. Use ordinary unsigned PDFs, keep originals and treat output as untrusted. This API does not sanitize, redact or replace content-stream text. Edit the source model and regenerate a PDF to revise the body.

### Text files

Pass `{"format":"md","source":"# Inventory\n"}` for exact UTF-8 content or `{"format":"txt","markdown":"# Inventory"}` to render Markdown. Use `Authoring.apply(.text(format: .csv, change: .cell(row: 2, column: 1, expected: "A", value: "B")), to: data)` for edits.

| Extension | Create from | Edit |
| --- | --- | --- |
| txt, md, html | source or Markdown | unique literal replacement, append |
| xml | UTF-8 XML or Markdown | source changes with XML validation and DTD rejection |
| json | JSON source | source changes with JSON validation |
| csv, tsv | delimited source or one Markdown table | one-based cell patch with expected value, append records |
| rtf | Markdown where AppKit or UIKit is present | experimental plain ASCII search within one top-level body run and Unicode replacement or paragraph append |

The UTF-8 paths preserve an existing BOM and bytes outside the edit. Source edits operate on the underlying markup. Supply your own escaping and newlines. Source HTML is opaque untrusted data and should never be served as trusted web content. Markdown HTML export rejects image references. XML and JSON syntax checks do not validate a schema. Delimited files use double-quote escaping, rectangular rows and at most 250,000 fields. Formula-like cells are rejected as a precaution. Prefer typed XLSX literals for spreadsheet consumers. Input and output text are capped at 8 MB, Markdown input at 4 MB. RTF patches accept simple documents up to 4 MB without fields, pictures or embedded objects. Keep originals.

### New native packages without caller templates (experimental)

Use `Authoring.create(.init(.pages, .markdown("# Results\n\nRevenue rose.")))` or `Authoring.pages(document)`. The library starts from a read-only resource and generates a new flat ZIP with a fresh document identity and native IWA content. No installed apps, scripts, network or caller template are required. Each output has an independent version and private ID. The existing template and editing APIs remain available. Creation operations marked in both `create` and `experimental` are available for testing. Verify in your target app before deploying.

Pages supports up to 10,000 paragraphs and 2 MB, built-in title and heading styles, body text, literal code and lists with text markers. Inline Markdown is projected to plain text. An empty Document creates a blank file. Use DOCX for rich inline styles, links, custom themes, headers, footers, page breaks, tables and images.

The bundled Letter.iwaseed uses the [cupertino-files blank Pages document](https://github.com/den-frie-vilje/cupertino-files/tree/949c4bb2a95793c92a4e82c7dd1077d1a5abf446/data/blanks) at revision 949c4bb, with its MIT notice in NativeResources. The source file reports format version 14.4.1. Version stamps are not proof of application compatibility.

Use `Authoring.numbers(workbook)` or a `numbers` request with one workbook or one Markdown table. A fresh table supports up to 256 rows, 64 columns and 4 MB of string data. Cells are editable native text, finite Decimal128 numbers, booleans or blanks. A sheet with `table: true` and two or more rows uses a header row. An empty workbook starts with one blank cell. Use XLSX for formulas, custom formatting, charts or multiple sheets.

Grid.iwaseed is the [numbers-parser](https://github.com/masaccio/numbers-parser) 4.23.2 empty workbook (format version 14.1.1) with previews removed. Its license is included in NativeResources. No Python code is used at runtime.

Use `Authoring.keynote(presentation)` or a `key` request with a presentation or Markdown for a traditional flat Keynote package. Slides.iwaseed was saved in Keynote 14.5 with one widescreen slide. The writer creates independent slide records, editable titles, body paragraphs and speaker notes. It uses one title-and-body layout for all text slides. An empty presentation creates one blank slide. Keep text short and check overflow in your target app. Limits are 100 slides, 2 MB total, 400 UTF-8 bytes for a single-line title, 4,096 for body text and 32,768 for notes per slide. Use PPTX for custom designs, pictures, tables or charts.

Apple [introduced Keynote X import and export in Keynote 16.0](https://support.apple.com/guide/keynote/tan700f60676/mac). For recipients with older versions, choose `key` or PPTX. The experimental `keyx` format uses a separate ZIP/JSON interchange model. No version of Keynote is required to generate either format. Neither format guarantees fidelity in any particular app release.

```swift
let report = try Authoring.create(.init(.pages, .markdown("# Results\n\nRevenue rose.")))
let costs = try Authoring.numbers(.init([.init("Costs", rows: [[.text("Plan A"), .number(45)]])]))
let deck = try Authoring.keynote(.init([.init("Results", body: "Revenue rose.", notes: "Show Q1.")]))
```

To generate native examples on macOS, point `PICODOCS_NATIVE_EXAMPLES` at an existing output directory and run `swift test --filter NativeCreationTests`. This replaces Recommendation.pages, Costs.numbers and Decision.key in that directory.

### Application checks

The coffee examples were opened and exported to PDF on macOS with Pages, Numbers and Keynote 16.0. Pages rendered the one-page native report and two-page DOCX. Numbers read the native table and opened both XLSX sheets with the cost chart. Keynote read the three-slide native deck and presenter notes, and rendered the seven-slide PPTX and Keynote X decks. These checks cover the samples only. Microsoft Office and iWork 14.5 rendering remain unverified. The apps were used for development checks only.

### Editing Word paragraphs and table cells

Call `Authoring.wordTargets(in:)` for a Codable list of editable locations, literal text and paragraph style IDs. Count direct body paragraphs and tables separately from one, including skipped blocks. Refresh after inserting or removing a paragraph. Each edit checks the exact previous text, including tabs, line breaks and Unicode normalization.

```swift
let changes: [Authoring.WordEdit] = [
  .paragraph(number: 2, expected: "Old text", text: "New text"),
  .cell(table: 1, row: 2, column: 3, expected: "Draft", text: "Approved"),
  .insertAfter(paragraph: 2, expected: "New text", text: "Follow up next week."),
  .removeParagraph(number: 3, expected: "Follow up next week.")
]
let revised = try changes.reduce(docx) { try Authoring.editWord($1, in: $0) }
```

Replacements preserve surrounding formatted runs and use the first affected run for changed text. Insertions inherit paragraph and first-run properties. Use plain text here. Only the main Word part changes. Positional edits support transitional Word XML with the usual w prefix, direct body paragraphs and single-paragraph cells in simple unmerged tables. They skip drawings, hyperlinks, revision markup, section breaks and other complex content and refuse documents containing cross-run field markers. Bookmarked paragraphs can be updated but cannot be removed.

### Excel formulas and numeric caches

Use `calculated` when the model knows the expression. `Authoring.xlsx` resolves dependencies across sheets, writes native formulas and stores numeric results in both worksheet and chart caches. Use `try book.resolvingFormulas()` for a snapshot of the workbook with calculated cells converted to cached formula cells. Keep the original model to recalculate after changing inputs. Existing `.formula(_:cached:format:)` cells retain their caller-supplied numeric caches, which also serve as inputs to dependent cells. Their expressions are checked for supported syntax and known sheets, without computing or verifying the supplied result.

```swift
let book = Authoring.Workbook([
  .init("Costs", rows: [
    [.text("Unit price"), .text("Quantity"), .text("Total")],
    [.number(19.99), .number(3), .calculated("ROUND(A2*B2,2)", format: .currency)]
  ]),
  .init("Summary", rows: [[.calculated("IF(Costs!C2>0,Costs!C2*10%,0)")]])
])
let file = try Authoring.xlsx(book)
```

The corresponding JSON cell is `{"calculated":{"_0":"ROUND(A2*B2,2)","format":"currency"}}`. Use `Authoring.FormulaFunction.allCases.map(\.rawValue)` to discover functions.

- Use uppercase function names and A1 columns, optional dollar signs, decimal numbers, parentheses, arithmetic (+ - * /) and postfix %. Omit the initial equals sign and spaces outside quoted sheet names. For example, `SUM('Team A''s plan'!$B$2:B8)` references another sheet in this workbook.
- SUM, MIN, MAX, COUNT and AVERAGE accept rectangular ranges, references and numeric expressions. References in aggregates skip blanks, text and booleans. Scalar arithmetic treats blanks as zero and booleans as one or zero. Text operands are unsupported.
- ABS takes one expression. ROUND takes a value and a literal number of digits from -15 through 15. IF takes a numeric condition or comparison (=, <>, <, <=, >, >=) and two numeric expressions. Arithmetic errors in the unselected branch are ignored. All references in both branches must be valid and acyclic for automatic evaluation.
- Supply explicit empty cells for blanks in referenced ranges. Automatic evaluation requires references inside the supplied grids. Unsupported functions, external workbooks, division by zero and nonfinite results produce errors. Literal text cells never execute as formulas.
- The evaluator uses Double arithmetic and decimal rounding for ROUND. Results can differ from spreadsheet applications for extreme magnitudes and floating-point precision. Limits include 2,048 UTF-8 bytes per expression, 32 nesting levels, 100,000 cells per range, 512 pending dependencies in a chain, and workbook budgets of 16 MB of expression processing and two million reference visits across validation and evaluation. Formula cells are for XLSX creation. Structural grid edits and native Numbers generation still require literal inputs.

### PowerPoint slide masters and templates

Use an optional master for PPTX or create a reusable Office template with POTX. The ordinary PPTX API keeps its original behavior. Both use the presentation theme and local asset keys.

~~~swift
let master = Authoring.PowerPointMaster("Studio", footer: "PLANNING", logo: "mark")
let deck = try Authoring.Presentation(markdown: "# Review\n\nBudget outlook")
let file = try Authoring.pptx(deck, master: master, assets: assets)
let template = try Authoring.potx(deck, master: master, assets: assets)
let revised = try Authoring.apply(.pptx(.masterFooter(expected: "PLANNING", text: "APPROVED")), to: file)
~~~

~~~json
{"format":"potx","master":{"name":"Studio","footer":"PLANNING"},"markdown":"# Review\n\nBudget outlook"}
~~~

The master carries one shared logo and footer. Title, section, title and text, and two-column slides use editable layout placeholders with inherited positions. Closing slides reuse the title layout. Rich media, custom compositions and appended canvases use the blank layout with independent shapes. Custom overlays can cover the master. Reserve the bottom 40 points for branding. The footer edit targets the original dedicated master shape in a generated PPTX. Arbitrary third-party template import is outside this API.

### Word table and picture editing

Set `Document.wordTableStyle` to `.init(columnWeights: [3,2,2])` for a three-column report. Widths are relative across the text area. Omit weights for equal widths. The style applies to all Word tables and uses the document theme, a bold repeating header and native row banding. Set `banded` or `repeatHeader` to false to disable either.

~~~swift
let revised = try Authoring.editWord(
  .insertRow(table: 1, after: 2, expected: ["A","2","4"], values: ["B","3","6"]),
  in: source)
let illustrated = try Authoring.editWord(
  .picture(afterParagraph: 2, expected: "Overview", asset: "photo", width: 320),
  in: revised, assets: assets)
~~~

Use one-based body paragraph numbers and exact row contents from wordTargets. Row insertion inherits cell, paragraph and first-run properties. Removal takes the expected row values and keeps at least one row. Use simple rectangular tables with single-paragraph cells. Merged, bookmarked and complex tables are outside this path.

`Authoring.wordPictures(in:)` returns the paragraph, embedded relationship ID and alt text of simple inline pictures in dedicated paragraphs. Pass the current paragraph and ID to `replacePicture` or `removePicture`. Supply new assets through the editWord overload or apply. Replacement fits inside the old bounds, updates supplied alt text and leaves other references untouched. Removal deletes the picture paragraph. Existing media parts and relationships are retained, so these operations are unsuitable for secure redaction.

### Editing formulas in an existing XLSX workbook

Use \`Authoring.formulaTargets(in:)\` to inspect stored numeric values, formula expressions and caches. The formula edit path accepts a batch of up to 256 distinct existing numeric or formula cells. A stale value, unsupported expression or circular dependency fails the entire batch. Changes can replace formulas, convert numbers to formulas and back, or update numeric inputs.

~~~swift
let changes: [Authoring.FormulaEdit] = [
  .init(sheet: "Inputs", cell: "B2", expected: .number(2), value: .number(3)),
  .init(sheet: "Equipment", cell: "D3", expected: .number(1200),
        value: .formula("B3+C3*Inputs!$B$2"))
]
let revised = try Authoring.editFormulas(changes, in: data)
~~~

~~~json
{"formulas":{"_0":[{"sheet":"Inputs","cell":"B2","expected":{"number":{"_0":2}},"value":{"number":{"_0":3}}}]}}
~~~

This path evaluates all numeric formulas using the same subset as XLSX creation. It refreshes dependent worksheet caches and complete single-column numeric chart series, retains cell formatting and unrelated parts, and requests recalculation on open. The existing literal editor remains available for simple cell changes. Grid insertions take literal values and translate supported A1 formulas already in the workbook.

Use unprotected transitional worksheets with explicit row and cell addresses and up to one million projected cells overall. Empty tabs are supported. References to omitted blanks expand this budgeted rectangle without adding cells to the file. The path excludes shared or array formulas, calculation chains, calculated table columns, merged cells, macros, external workbooks and unsupported chart ranges. It only interprets text cells as nonnumeric inputs. Use a workbook with supported formulas throughout, even on unchanged worksheets.

## Reusing corporate Office files

Use `OfficeTemplate.render(from:values:assets:)` with a caller-supplied package. The `create` list in capability discovery covers inputs to `Authoring.Request` only.

Keep a trusted, blank DOCX, PPTX or XLSX and save a Codable field map alongside it. Choose the locations once from inspectOffice. Each invocation takes fresh values and returns a separate package. The original document needs no special placeholder syntax.

```swift
let page = try Authoring.inspectOffice(original, format: .pptx)
guard let title = page.targets.first else { return }
let template = Authoring.OfficeTemplate(.pptx, fields: [.init("customer", title)])
let proposal = try template.render(from: original, values: ["customer": .text("Northwind")])
```

Use a name at several distinct locations to repeat a value. The map binds whole editable targets, including single slide runs, Word pictures, simple worksheet text and numeric inputs. Expected text or values protect against stale edits. Numeric changes recalculate together. Use up to 32 locations, 16 MiB input and 64 MiB cumulative input to individual replacements. Editing retains hidden content, external references and metadata. Start from an approved template suitable for the intended recipient. This API does not sanitize documents or guarantee that longer text fits a pre-existing box.

## Reviewing Office exports on macOS

Generate the samples above. Open each Office file in the app under test,
record the version and any repair or missing-font warnings, then export a
PDF with one page per slide. Keep the app exports separate from the
PicoDocs PDFs. In the repository root run these developer-only checks.

\`\`\`sh
swift Extras/ReviewOfficeExport.swift Keynote.pdf keynote.png Decision.json
swift Extras/ReviewOfficeExport.swift PowerPoint.pdf powerpoint.png Decision.json
swift Extras/ReviewOfficeExport.swift Pages.pdf pages.png
swift Extras/ReviewOfficeExport.swift Numbers.pdf numbers.png
\`\`\`

The script refuses to overwrite a proof. It checks searchable text on each
page and, for slides, title order, page count and widescreen proportions.
Inspect the PNG sheets for crop, overlap and line breaks. Check that native
objects still edit in the source app, including the chart and its values,
speaker notes and the workbook formulas. A PDF proof cannot verify those
properties or guarantee compatibility with another app or version.

### Structural editing of native Excel tables

Use the same one-based `grid` edit on an existing XLSX. The `tableGrid` capability covers rectangular worksheet tables with one row of text headers, ordinary data rows and an optional unfiltered autoFilter. Edits inside a table resize the table and filter together. Appending at the sheet boundary extends a table touching that edge. A new first column is included when the table spans the full width. Inserting above a table moves it down. Keep the frozen header in place.

Supply a distinct, nonblank text header for each table crossed by a new column. Existing column IDs, styles and unaffected parts are retained. New rows take plain literals and inherit matching cell styles and custom height from the next table row, or the preceding row when appending. A table must retain its header, one column and one data row. Totals, active filters and sort states require a different editor. See the structured formula subset below. A1 formulas follow the normal grid rules.

### Structural edits with Excel charts

The `chartGrid` capability covers local charts with paired vertical text categories and numeric values, including formula results. Each pair needs matching rows on the same sheet and complete point caches. The chart can be drawn on a different sheet. Inserting or deleting inside the plotted range updates both caches and their point counts. A full data series from row 2 to the last row includes a new first or appended data row. Columns and chart anchors move with the edited grid.

Keep the plotted columns and at least one point. Use inline or shared text labels, complete numeric values and ordinary one-cell or two-cell chart frames. Unsupported inputs include external data, pivot charts, point-specific formatting, extension content, other drawing shapes and incomplete caches. The operation fails before returning a modified file if the references cannot be updated safely.

The authoring example generates `Costs-Revised.xlsx` from `Costs.xlsx`. It adds a quote to the table, sets its total with `editFormulas`, and inserts a column before the price. The exported chart now reads the four totals in I2:I5.

### Shared Excel strings

The `sharedStringsGrid` capability accepts shared string cells alongside inline strings. Grid edits preserve shared indices and rich runs. Header checks and chart caches use the decoded display text. New literals use inline storage. Deleting a reference updates the optional workbook-wide reference count, leaving existing string items in place. This is not a redaction tool. Unused strings can remain in the file.

The shared string part must be local and reachable through the workbook. Invalid indices fail the transaction. Existing XML size and node limits apply.

### Structured Excel formulas

`structuredReferences` lets numeric formulas refer to a table field by name. For example, create a sheet with `table: true` and columns Qty, Unit price and Amount. Use `.calculated("[@Qty]*[@[Unit price]]")` in Amount and `.calculated("SUM(Table1[Amount])")` on a summary sheet. The exporter uses Table1 for a table on the first sheet, Table2 on the second and so on. Existing tables retain their own names.

The evaluator supports current-row fields (including `Sales[[#This Row],[Qty]]`) and one data column as an aggregate argument (including `Sales[[#Data],[Qty]]`). Moving columns keeps these names intact and translates A1 references separately. Deleting a field still in use fails. A calculated-column template must use the supported grammar without A1 references. Row insertions take explicit values. Use a formula edit to set a new cell's expression.

Totals, header selectors, special-character escapes, multi-column selectors, array formulas and external workbooks are unsupported.

### Sparse worksheets

The `sparseGrid` capability uses explicit one-based row numbers and A1 cell addresses. Insertions take the entire logical row or column, counting gaps from A1 through the furthest stored coordinate or declared dimension. Use `.empty` to leave a gap. Missing rows are materialized only when the inserted column supplies content. Existing row heights, cell formatting, formulas, simple selections and frozen headers move with the grid.

For example, to insert column C on a worksheet with data only in B2 and D7, pass seven values, including blanks for any positions to leave empty. The original D7 becomes E7. Unordered or duplicate cells, missing addresses, merges and multi-cell selections are unsupported. The editor limits the logical projection to one million cells and 100,000 rows.

### Multi-series Excel charts

For a native clustered column chart, set `chart: .init("Quarterly revenue", labels: 1, values: 2, additionalValues: [3, 4])`. Use one-based worksheet columns and put short text titles in row 1. Each series links its legend entry to its header. Creation supports up to six numeric series with 1–1,000 text categories. Single-series requests keep the existing API and appearance.

`multiSeriesGrid` supports editing up to 32 paired vertical series per existing chart with complete caches. The editor follows linked single-cell titles, values and categories, and retains series order, colors and legend settings. It rejects deletion of a plotted column, a linked title cell or the final point. Numeric category axes, discontinuous data, per-point overrides, unsupported references and external sources are outside this subset.

The test fixtures `openpyxl-sparse.xlsx` and `xlsxwriter-markets.xlsx` were generated independently with openpyxl and XlsxWriter. The latter combines two chart series, shared strings, omitted rows and structured formulas. Set `PICODOCS_SAMPLE_DIRECTORY` to an existing directory and run `swift test --filter MultiSeriesGridTests` to write an edited copy and a newly created chart workbook.

### Measuring and continuing presentations

Set `presentation.continuations` to true to split longer text and textImage bodies and balance large table or comparison slides across pages. Pagination repeats titles and table headers, retains images and places speaker notes on the first page of each group. Explicit coordinates and other layouts stay as authored. The default retains the requested slide count. Use `try deck.paginated()` to inspect the resulting deck before editing by slide number. Choose `.iris` or `.graphite` for additional color and font presets.

Canvas outputs (PPTX, POTX, slide PDF and Keynote X) use local Core Text line measurement on Apple platforms and estimated widths elsewhere. Call `Authoring.layoutWarnings(deck, assets: assets)` for text under 14 points or overlapping content frames. Warnings use one-based output slide and item indices. They include intentional overlays and exclude decorative fills. They cannot predict every font substitution, animation, master or viewer difference. Check important documents in the recipient application.

### Additional local Excel functions

The evaluator supports numeric COUNTIF, SUMIF and AVERAGEIF criteria (a number, a numeric expression or a quoted numeric comparison like `">=20"`), two equal-size ranges for SUMPRODUCT, and three-argument numeric XLOOKUP with exact first-match semantics. Use aligned, equally sized ranges and numeric criteria or lookup cells. XLOOKUP uses a single row or column and serializes with the Excel `_xlfn.` prefix. Text, wildcards and approximate matching are unsupported.

DATE accepts valid dates in 1900–9999. YEAR, MONTH and DAY interpret positive Excel serials using the 1900 date system, including serial 60. Date overflow, two-digit years, the 1904 system and locale-dependent date strings are outside this subset. Grid changes translate ranges before recomputing the caches.

Set `Authoring.Chart.kind` to `bar` for horizontal bars or `line` for lines with markers. The default is `column`. All three use editable series linked to worksheet cells. To generate comparison workbooks from the same dataset, set PICODOCS_SAMPLE_DIRECTORY to an existing output folder and run the ChartKindTests suite.

### Brand kits and named fields

Supply an optional `Request.brand` with a name, theme, optional footer and optional
slideLogo asset key. It overrides the content palette. Word defaults to the brand
name in the header, the supplied footer and page numbers. Explicit Word furniture
wins. Excel uses the shared palette and font. PowerPoint uses a matching master
and cannot take a second master. See `BrandKit.formats`.

For existing documents, use `OfficeTemplate.discover(in:format:)` to compile
whole-field markers such as `{{client}}` from inspectable Word paragraphs,
table cells, picture alt text, slide runs and worksheet labels. Keep each marker
alone in one location. Word picture fields verify the exact marker before
replacement. Supply descriptive alt text without marker delimiters. Omitting
alt text clears the filled marker. Ordinary picture edits keep existing
descriptions by default. Discovery only scans editable targets. Verify the field
list against the intended template before offering it to a model. Repeated
names share a value. Add numeric or formula fields explicitly. Pass the original
bytes and JSON such as `{"client":{"text":"Northwind"}}` to
`render(from:json:assets:)`. Images use caller asset keys. Templates support
up to 32 locations and 16 MiB, with the existing cumulative edit budget.

### Slide design edits

Use the shape ID from slide inspection and its full text (paragraphs separated
by LF) for `design`. Supply a subset of frame, size in points, font, bold, text
color and fill. This targets ungrouped shapes with explicit properties. Position
uses the standard 960 × 540 canvas. The `background` operation sets an inherited
or explicit RGB background. Unsupported styles fail before a package is returned.

For PPTX plots, name the first series with `firstSeries` and supply up to five
`additional` series, each with a name and equally many values. Use `seriesValue`
with one-based series and point positions. The editor verifies numeric caches
against the unshared embedded workbook. The original `chartValue` targets
single series only. PDF and Keynote X reject multi-series plots.

### Excel planning

Use SUMIFS, COUNTIFS and AVERAGEIFS with up to 16 same-size numeric
criteria ranges. XLOOKUP accepts an optional literal numeric fallback, exact
match mode 0 and search direction 1 or -1. LEN and case-sensitive FIND use
literal strings or plain text cells and count UTF-16 units. Formula results
stay numeric. The same parser handles creation, recalculation and A1 shifts.

Use `Workbook.applying` for adding sheets or moving, renaming and removing
them before formulas. These operations work on the Swift model. For XLSX,
`Sheet.rules` supports decimal input validation and emphasizing cells above
a threshold using the theme accent. Rules start below the header. Apply
rules after grid edits. Grid edits reject unsupported reference-bearing rules.

### Word review operations

Use a one-based editable paragraph and its exact expected text for
`richParagraph`, `comment`, `footnote` and `revision`. Rich replacement keeps
paragraph properties and replaces the runs explicitly, including optional
HTTPS hyperlinks. Links are stored without fetching them. Comments attach
to the whole paragraph and footnotes append a native reference. A revision
tracks deletion and insertion for a single plain run. These operations
do not accept or reject existing revisions. Complex targets may disappear
from plain paragraph inspection after editing.

`contents` prepends a linked snapshot of bookmarked Heading1–Heading3
paragraphs. Run it last, after the headings are final. It has no generated
page numbers or auto-updating Word fields.

### Local quality checks

`Authoring.createChecked(request, assets: assets)` returns Office bytes and a
Codable report. Normal validation still refuses overflowing content. Slide
warnings cover overlaps, small type and approximate contrast against the
nearest solid panel or background, before any master or application overrides.
Contrast uses 3:1 for large text and 4.5:1 for smaller text. This cannot
measure image backgrounds, font substitution or application rendering.

`qualityReport(in:format:)` checks existing DOCX, XLSX, PPTX and POTX
packages for missing parts, duplicate relationship IDs, unresolved r:id,
r:embed and r:link attributes, missing picture descriptions and stale
numeric worksheet caches. It expects standard Office paths and prefixes.
Unsupported recalculation emits calculationUnchecked. The report is capped
at 128 findings and the scan at one million nodes. No network checks occur.
