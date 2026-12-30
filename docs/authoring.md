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
