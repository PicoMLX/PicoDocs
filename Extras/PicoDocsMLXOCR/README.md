# PicoDocs MLX OCR

This optional Swift package uses LightOnOCR on Apple silicon Macs running macOS 15 or later. The root PicoDocs package has its own dependencies and still uses Apple Vision by default.

Add `Extras/PicoDocsMLXOCR` as a local Swift package from your PicoDocs checkout and link its `PicoDocsMLXOCR` product. Register the same service for both image and scanned PDF recognition if you want both to use the model.

```swift
import PicoDocs
import PicoDocsMLXOCR

let ocr = MLXOCRService()
let registry = DocumentConverterRegistry.default
    .registering(ImageOCRConverter(ocr: ocr), priority: -1)
    .registering(PDFConverter(ocr: ocr), priority: -1)

let text = try await PicoDocsEngine.export(
    data: imageBytes, filename: "scan.png", to: .plaintext, registry: registry
)
```

The default uses the pinned LightOnOCR-3-0.8B 4-bit checkpoint. First recognition downloads about 652 MB into the Hugging Face cache. The service reuses the loaded model. `MLXOCRService(quantization: .eightBit)` selects the corresponding 8-bit files. For another LightOn-compatible Hub repo, supply its ID and revision and use the same `4bit` or `8bit` subfolder convention. `MLXOCRService(modelDirectory:)` accepts an already downloaded checkpoint directory and performs no Hub download.

The model infers the language from the image. The converters can keep recognized headings and tables as Markdown. Choose the plaintext export format when your application needs text only. Use the normal `enableOCR` flag to skip recognition. [Model and license](https://huggingface.co/prithivMLmods/LightOnOCR-3-0.8B-MLX/tree/8b51c20e64c1dec96c34b6c09cadf191c9bbb510)

Run the offline unit tests with `swift test --package-path Extras/PicoDocsMLXOCR`. To include the native recognition test, set `PICODOCS_MLX_OCR_WEIGHTS` to the local 4-bit folder that contains `config.json` and the tokenizer and weight files.
