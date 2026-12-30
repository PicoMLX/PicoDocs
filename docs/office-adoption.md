# Inspecting and editing Office files

A local model can request a page of targets, select one and supply a replacement. The host supplies the current file bytes, format and any approved assets. Use [the creation API](authoring.md#one-entry-point-for-a-local-model) for new files.

~~~swift
let page = try Authoring.inspectOffice(bytes, format: .docx, limit: 10)
let response = try JSONEncoder().encode(page)
// After the caller selects a target and supplies a replacement
let updated = try Authoring.apply(json: editJSON, to: bytes, format: .docx, assets: assets)
~~~

For example, if the second paragraph still reads “Draft”, the following edit changes just that paragraph even if another paragraph has identical text.

~~~json
{"office":{"target":{"paragraph":{"number":2,"expected":"Draft"}},"value":{"text":"Approved"}}}
~~~

Read the optional `inspect` field in `Authoring.capabilities` to discover target kinds. Copy the returned target unchanged, including native IDs and exact Unicode text. For a smaller model, retain the targets in the caller's request scope and let the model choose an index. Construct `Authoring.Edit.office(target:value:)` using the selected target.

| Format | Targets | Replacement | Guard |
| --- | --- | --- | --- |
| DOCX | `paragraph`, `tableCell` | `text` | Position and exact prior text |
| DOCX | `picture` | `asset` | Paragraph and inline picture relationship ID |
| PPTX | `slideText` | Single-line `text` | Literal run, slide and shape identity, position and text |
| XLSX | `worksheetText` | Plain `text` | Sheet, address and exact previous string |
| XLSX | `number`, `formula` | `number` or `formula` | Sheet, address and previous number or expression |

Worksheet text follows numeric targets in sheet and cell order. This includes Markdown table exports. Text inspection and replacement require a workbook without formulas, native tables or charts. This avoids changing headers, labels or dependent caches the literal editor cannot synchronize. Rich strings are skipped. A leading equals sign remains literal text.

A picture's alt text and a formula's cached result provide context. Neither is a revision check. The format-specific editors still cover additional operations such as slide moves, Word row insertion and literal spreadsheet text edits. Inspection omits unsupported targets. An edit can still fail, for example if another formula in the workbook cannot be evaluated.

## Paging and recovery

Start at offset zero. Use `nextOffset` on unchanged bytes until absent, even when the page is empty. Each page examines up to 1–100 source targets (default 20) and fits within 64 KiB using the default compact JSON encoder. The `skipped` count reports individually oversized targets on that page. Values are never shortened to fit. Inspection accepts at most 128 MiB of input and can scan the entire package per call. Set separate host budgets for parsing, concurrency, page count and model context.

On a stale target, reread the current file and inspect again. On an unsupported edit, preserve the original and explain the limitation. Reject mismatched formats. The JSON overload accepts all `Authoring.Edit` cases for the selected format. If the tool only permits inspected replacements, construct the typed office edit in the host and allow only targets issued for that file revision.

## Before enabling a shared tool

1. Pin the same reviewed PicoDocs revision in PicoCore, its example and both apps. Expose creation, inspection and editing through PicoCore. Filter capabilities by platform, host policy and experimental status.
2. Resolve file handles and asset keys within the initiating account and conversation. Treat all returned strings as untrusted content. Bind each page to a file revision and recheck permissions and revision at save time. Use atomic compare-and-write or return a new copy. Two revisions can have identical target values.
3. Exercise creation, preview, download, reopening and editing in both apps with a local model. Include same-named files in two accounts, stale saves, missing assets, interrupted writes and malformed packages. Verify failures leave the source unchanged.
4. Start with DOCX, XLSX and PPTX plus PDF export where available. Open representative outputs and edited third-party files in Word, Excel, PowerPoint and supported iWork versions. Check fonts, pagination, overflow, chart results and preserved content after a save and reopen. Keep native iWork creation opt-in during compatibility testing. Offer the matching Office format for older readers.

## Edit plans v1

Use `Authoring.editContext(in:format:slide:)` for structure and a sample step. Use `inspectForPlan` for the regular Office target page or an empty page for PDF and UTF-8 sources. Actions indicate candidates. Validate the exact plan against the same bytes before committing.

~~~json
{"version":1,"format":"pptx","steps":[{"duplicate":{"slide":1}},{"notes":{"slide":2,"text":"Compare the updated figures"}},{"move":{"slide":2,"to":3}}]}
~~~

Decode as `Authoring.EditPlan`, or construct one with a format and typed edits. Use `Authoring.validate(_:on:format:assets:)` to obtain the resulting size without saving. Use `execute(planJSON:on:format:assets:)` to get the complete result. The trusted format comes from the caller. Operations run in order, using the preceding result and one-based positions. On failure discard the plan and check the one-based StepFailure.step, code and message. Cancellation propagates. A host must check the file revision again before publishing.

Steps use the Codable WordEdit, SlideEdit, PDFEdit or TextChange payload directly. For example, append a paragraph with `{"append":{"_0":"New paragraph"}}`. XLSX accepts grid, formulas and guarded office edits. This intentionally excludes the low-level literal editor that can bypass cache checks. Source formats are TXT, MD, CSV, TSV, XML, JSON and HTML. Use only local asset keys. These operations do not sanitize content.

Use at most 16 steps and 1 MB of JSON. Input and intermediate files are capped at 32 MiB each and 128 MiB cumulative input across steps. Individual editors enforce additional limits. Validation performs the same work as editing. For a single immediate save, execute once in memory and publish the returned bytes.

### Additional Word and PowerPoint steps

- Word `{"style":{"paragraph":1,"expected":"Decision","style":"Heading2"}}` selects an existing paragraph style by ID. Inspect the first 64 paragraph style IDs in the edit context. Run formatting takes precedence over inherited properties.
- Word `{"header":{"expected":"Draft","text":"Approved"}}` and `footer` update a single default header or footer with one text run. Keep page numbers and paragraph styling. For PicoDocs files omit the three spaces reserved before the page number when quoting the old label.
- PowerPoint `{"chartValue":{"slide":1,"point":2,"expected":14,"value":34}}` updates a numeric point in a PicoDocs single-series column chart. Both the embedded Series workbook and the chart cache must agree. A duplicated slide sharing the same chart requires an independent chart before editing.

### Discovering the JSON for a step

Request structure only when you need it. The optional `stepExamples` field of an edit context contains separate JSON strings, one per illustrative operation or variant. Select a single example, decode it as an object and substitute values from the actual inspection. For example, to change a slide chart, choose the `chartValue` step and set the one-based slide and point, previous value and new value. For an image, supply a local asset matching its key. The `example` field remains available for callers that want a single step.

Use `Authoring.EditPlan.examples(for:)` to retrieve the same templates without a document. They are encoded from typed Swift values, with a total encoded size below 2 KiB per format in tests. These are independent examples with placeholder data. Do not submit the collection as a plan or assume its example targets exist in a particular file. Always inspect and validate the selected steps first.
