# Third-party test corpus

These fixtures and reference outputs come from the upstream commits below. `CorpusTests.swift` exercises PicoDocs' current import behavior. `SpreadsheetPackageTests.swift` verifies XLSX package part lookup.

| Fixture | Upstream path | Coverage |
| --- | --- | --- |
| `csv-spectrum/*.csv` and `*.json` | `csvs/` and `json/` | Quoting, empty fields, CRLF, embedded newlines, and UTF-8 |
| `tesseract/phototest.tif` and `phototest.txt` | `testing/phototest.*` | English OCR and reference text |
| `tesseract/eurotext.tif` and `eurotext.txt` | `testing/eurotext.*` | European languages and diacritics |
| `tesseract/phototest-rotated-*.png` | `testing/phototest-rotated-*.png` | Rotation and text order |
| `tesseract/arabic.tif` and `hebrew.png` | `testing/arabic.tif` and `testing/hebrew.png` | Arabic and Hebrew text recognition, tracked in #119 |
| `python-pptx/tbl-cell.pptx` | `features/steps/test_files/tbl-cell.pptx` | Grid alignment across merged cells |
| `poi/xlsx-jdbc.xlsx` | `test-data/spreadsheet/xlsx-jdbc.xlsx` | Absolute workbook target |
| `poi/SimpleStrict.xlsx` | `test-data/spreadsheet/SimpleStrict.xlsx` | Strict OOXML namespaces |
| `poi/SimpleMacro.xlsm` | `test-data/spreadsheet/SimpleMacro.xlsm` | Unrelated VBA project relationship |
| `poi/CustomXMLMappings.xlsx` | `test-data/spreadsheet/CustomXMLMappings.xlsx` | Unrelated custom XML relationship |
| `poi/59746_NoRowNums.xlsx` | `test-data/spreadsheet/59746_NoRowNums.xlsx` | Implicit row and cell coordinates |
| `poi/InlineString.xlsx` | `test-data/spreadsheet/InlineString.xlsx` | Rich inline strings and implicit cell coordinates |
| `poi/56511.xlsx` | `test-data/spreadsheet/56511.xlsx` | Plain and multi-run shared strings |
| `poi/sample-beta.xlsx` | `test-data/spreadsheet/sample-beta.xlsx` | Legacy Office 2007 beta shared-string items |
| `poi/poc-shared-strings.xlsx` | `test-data/spreadsheet/poc-shared-strings.xlsx` | Rejects an oversized shared-string item |
| `poi/60384.xlsx` | `test-data/spreadsheet/60384.xlsx` | Style-only terminal rows at Excel’s row limit |
| `poi/FormulaEvalTestData_Copy.xlsx` | `test-data/spreadsheet/FormulaEvalTestData_Copy.xlsx` | Shared-string references, styled numbers, dependent formulas, and preserving unrelated worksheets during editing |
| `pdfjs/copy_paste_ligatures.pdf` | `test/pdfs/copy_paste_ligatures.pdf` | Ligature text and its equivalent letters |
| `pdfjs/IdentityToUnicodeMap_charCodeOf.pdf` | `test/pdfs/IdentityToUnicodeMap_charCodeOf.pdf` | Identity Unicode mapping |
| `pdfjs/vertical.pdf` | `test/pdfs/vertical.pdf` | Vertical Japanese text |
| `pdfjs/hello_world_rotated.pdf` | `test/pdfs/hello_world_rotated.pdf` | Text across five rotated pages |
| `pdfjs/Type3WordSpacing.pdf` | `test/pdfs/Type3WordSpacing.pdf` | Type 3 word extraction and spacing, tracked in #110 |
| `tika/testEPUB.epub` | `tika-parser-miscoffice-module` test documents | Chapter spine order, headings, and lists |
| `tika/testNumbers2013.numbers` | `tika-parser-apple-module` test documents | Pre-BNC Numbers table storage |
| `tika/testEXCEL_signed.xlsx` | `tika-parser-microsoft-module` test documents | Workbook with a digital-signature relationship |
| `numbers-parser/issue-18.numbers` | `tests/data/issue-18.numbers` | SheetJS table and cell strings stored without envelope object references |
| `tika/testKeynote2018.key` | `tika-parser-apple-module` test documents | Nested index in a zipped Keynote package directory |
| `numbers-parser/issue-32.numbers` | `tests/data/issue-32.numbers` | Nested index and table data in a zipped Numbers package directory |
| `readability/dev418.html` | `test/test-pages/dev418/source.html` | Article and section headings |
| `readability/lazy-image-3.html` | `test/test-pages/lazy-image-3/source.html` | Lazy images with `data-src` and no `src` |
| `readability/mathjax.html` | `test/test-pages/mathjax/source.html` | MathJax with assistive MathML and adjacent prose |
| `readability/aclu.html` | `test/test-pages/aclu/source.html` | Article in a panel whose class looks like a sidebar |
| `readability/medicalnewstoday.html` | `test/test-pages/medicalnewstoday/source.html` | Article in a wrapper whose class looks like a site header |

The three csv-spectrum `*_crlf.csv` fixtures have CRLF line endings, including inside quoted cells. Their upstream Git blobs use LF. The MathJax fixture is trimmed to the first three equations and surrounding text, omitting the script, stylesheet, and other equations. The ACLU and Medical News Today fixtures keep their article wrappers, opening paragraphs, and competing footers. The remaining fixture and reference files match their upstream blobs byte for byte.

## Sources and licenses

- [csv-spectrum](https://github.com/max-mapper/csv-spectrum/tree/d30e80f8b99d2eecb3778f1d7b9ed1cb425502ec), BSD-2-Clause, Copyright max ogden.
- [python-pptx](https://github.com/scanny/python-pptx/tree/278b47b1dedd5b46ee84c286e77cdfb0bf4594be), MIT, Copyright (c) 2013 Steve Canny.
- [Apache POI](https://github.com/apache/poi/tree/b014b071ab8ffe9ec025ae750c52ffdc02eeff27), [Apache License 2.0](LICENSE-Apache-2.0.txt).
  NOTICE: Apache POI, Copyright 2003–2026 The Apache Software Foundation. This product includes software developed at [The Apache Software Foundation](https://www.apache.org/).
- [Apache Tika](https://github.com/apache/tika/tree/867344ffd1309b7e751e197b907fb0dcda19c79e), [Apache License 2.0](LICENSE-Apache-2.0.txt).
  NOTICE: Apache Tika, Copyright 2007–2026 The Apache Software Foundation. This product includes software developed at [The Apache Software Foundation](https://www.apache.org/).
- [numbers-parser](https://github.com/masaccio/numbers-parser/tree/793047c7a2c62c0466f131eb716c8fad70a12d52), [MIT](numbers-parser/LICENSE-MIT.txt), Copyright 2021 Jon Connell. The [original SheetJS example](https://github.com/masaccio/numbers-parser/issues/18) was contributed by SheetJSDev.
- [numbers-parser](https://github.com/masaccio/numbers-parser/tree/5ec3694082e7003c824bb400eed97bd7e2eb9cd6), MIT, Copyright 2021 Jon Connell. The license terms appear below.
- [Mozilla pdf.js](https://github.com/mozilla/pdf.js/tree/4c9980324e36fe01d793facd690e014e96911cef), [Apache License 2.0](LICENSE-Apache-2.0.txt).
- The `Type3WordSpacing.pdf` blob matches [PDF Association’s original Type3Test.pdf](https://github.com/pdf-association/pdf-differences/blob/c69c58e13e4c504df1bcd9683dee26ab698d03c7/Type3WordSpacing/Type3Test.pdf), [Apache License 2.0](LICENSE-Apache-2.0.txt).
- [Mozilla Readability](https://github.com/mozilla/readability/tree/ab4027a8b37669745016869a37a504727992b2ba), [Apache License 2.0](LICENSE-Apache-2.0.txt).
- [Tesseract OCR test data](https://github.com/tesseract-ocr/test/tree/232ff181c66516116ec0e84c4963f70de15050fd/testing), [Apache License 2.0](LICENSE-Apache-2.0.txt).

### MIT License (python-pptx and numbers-parser)

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN
AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

### BSD 2-Clause License (csv-spectrum)

Redistribution and use in source and binary forms, with or without modification,
are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.
2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
(INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
