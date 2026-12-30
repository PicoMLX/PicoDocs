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

Themes use six-digit RGB colors. Start from grove, coast or plum. Text fitting estimates wrap and rejects excessive content. Fonts and final line breaks depend on the viewer.

## PowerPoint edits

Use `PowerPointTextEditor().applying(_:to:assets:)` with a Codable `Authoring.SlideEdit`. Positions start at one. For text use the shape ID and paragraph number returned by `textRuns(in:)`. Quote one unambiguous phrase. Replacement redistributes characters among existing styled runs. Fields, line breaks and unsupported linked runs are boundaries.

Structural edits target conventional Transitional PPTX packages (standard paths and prefixes, UTF-8). Append uses the first layout in a 960 × 540 pt deck and grove styling. Duplicate creates independent notes and shares referenced media and charts. Replace picture redirects one blip and retains its frame and crop. Table edits require a single literal cell run. Replacing notes replaces the body formatting. Removal rejects incoming links, sections and custom shows. These operations are for editing, not redaction. Unused assets, previews and metadata can survive. Unsupported extensions are copied without interpreting their internal references. A transaction repacks the ZIP, preserving unchanged file contents.
