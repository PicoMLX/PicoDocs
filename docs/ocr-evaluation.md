# OCR model evaluation

Keep Apple Vision as the PicoDocs default. Use **LightOnOCR-3-0.8B, 4-bit affine** for the first opt-in Mac backend. It matched the upright English reference and all three rotations, returned the expected Arabic and Hebrew words, and retained table structure. The 8-bit variant read the European sample slightly better and made more reading-order errors on the upside-down scan. The 4-bit model is also the first iOS candidate because it has the smallest tested download. Its table memory and latency warrant an on-device check before selecting an iOS model.

## Method

Tested on a Mac Studio with an Apple M5 Max and 128 GB unified memory, macOS 27.2.1 and Xcode 27.2. Vision used the public PicoDocs image conversion path. The other runs used Python 3.14.8, MLX 0.32.5, and mlx-vlm 0.8.1. All inference ran locally.

The inputs were the seven pinned Tesseract images from #79, the generated scanned-invoice PDF page used to exercise #77, and page 26 of the repository’s Tesla Q3 2024 PDF. Each engine received the same RGB PNGs. Poppler rasterized both PDF pages with a 1,400-pixel maximum side. Sample table rows and their five quarterly values were checked against the PDF’s text layer. [Tesseract inputs and references](https://github.com/tesseract-ocr/test/tree/232ff181c66516116ec0e84c4963f70de15050fd/testing)

Each variant loaded once, warmed on the invoice, and ran each page three times sequentially. Timings are medians of end-to-end recognition on an already loaded model. Peak RSS is the process high-water mark, including loaded weights. Peak MLX memory is the largest device-allocation high-water mark during a sampled page. Download sizes include weights, configuration, and tokenizer files. GB is decimal.

Load the pinned checkpoint folders below with `mlx_vlm.load`. Use the image-only chat template with thinking disabled for LightOn. Use `OCR:` for text pages and `Table Recognition:` for the table page with Paddle. Decode greedily with a budget of 512 tokens for ordinary pages and 4,096 for the table. Character error rate (CER) uses edit distance on visible text after Unicode normalization, lowercasing, and whitespace folding. The rotated scans use the upright English reference. The Arabic and Hebrew fixtures use the word and phrase assertions from #79.

## Local results

CER is a percentage. Lower is better.

| Engine | English | European | 180° | Left 90° | Right 90° | Invoice | Arabic | Hebrew |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- | --- |
| Apple Vision | 0.00 | 2.18 | 66.20 | 25.35 | 57.75 | 0.00 | No | No |
| LightOn 4-bit | 0.00 | 2.43 | 0.00 | 0.00 | 0.00 | 0.00 | Yes | Yes |
| LightOn 8-bit | 0.00 | 1.94 | 16.20 | 0.00 | 0.00 | 0.00 | Yes | No |
| Paddle 4-bit | 16.20 | 1.70 | 16.20 | 16.20 | 0.00 | 0.00 | Yes | No |
| Paddle 8-bit | 32.39 | 1.94 | 16.20 | 16.20 | 3.52 | 0.00 | Yes | No |

The European PNG produced a different Vision result from the original TIFF in #79. This comparison uses the identical PNG for every engine.

| Engine | Non-table median | Table page | Table structure | Peak RSS | Peak MLX | Download |
| --- | ---: | ---: | --- | ---: | ---: | ---: |
| Apple Vision | 54 ms | 0.161 s | No | 0.232 GB | — | System |
| LightOn 4-bit | 239 ms | 9.353 s | HTML table | 1.298 GB | 1.833 GB | 0.652 GB |
| LightOn 8-bit | 262 ms | 14.286 s | HTML table | 1.674 GB | 1.995 GB | 1.028 GB |
| Paddle 4-bit | 267 ms | 3.429 s | OTSL grid | 1.304 GB | 1.866 GB | 0.715 GB |
| Paddle 8-bit | 252 ms | 2.421 s | OTSL grid | 1.703 GB | 2.250 GB | 1.100 GB |

Both model families preserved row boundaries and all five values for the sampled Total revenues and Gross profit rows. Vision emitted lines and omitted some Gross profit values. Both Paddle variants misread the Hebrew sample and reached the ordinary-page token budget. LightOn 4-bit retained the selected Hebrew phrase with transcription errors elsewhere on the page. One page per script and one table provide an initial compatibility check.

## Checkpoints and Swift support

- **LightOnOCR-3-0.8B.** LightOn reports 85.5 on olmOCR-Bench and labels the weights Apache-2.0. The tested Apache-2.0 conversion uses the `4bit` and `8bit` folders. MLXVLM registers its `qwen3_5` architecture. The measurements used Python, and #81 should verify the exact checkpoint through Swift. [Vendor model card](https://huggingface.co/lightonai/LightOnOCR-3-0.8B) · [Pinned conversion](https://huggingface.co/prithivMLmods/LightOnOCR-3-0.8B-MLX/tree/8b51c20e64c1dec96c34b6c09cadf191c9bbb510) · [Swift model registry](https://github.com/ml-explore/mlx-swift-lm/blob/main/Libraries/MLXVLM/VLMModelFactory.swift)
- **PaddleOCR-VL-1.6.** Paddle reports 96.33 on OmniDocBench v1.6. Its base weights and the tested conversions specify Apache-2.0. The standard Swift registry lacks a `paddleocr_vl` entry. A standalone Swift port exists, with exact 1.6 compatibility still to be verified for this project. [Vendor card and license](https://huggingface.co/PaddlePaddle/PaddleOCR-VL-1.6) · [Pinned 4-bit](https://huggingface.co/mlx-community/PaddleOCR-VL-1.6-4bit/tree/c8987b277bdd8aaec8bd265d154f391bd03ad165) · [Pinned 8-bit](https://huggingface.co/OpenGryd/PaddleOCR-VL-1.6-MLX-8bit/tree/dba7c66b4614170eeb132bff0abe4b6dd836a504) · [Swift port](https://github.com/Lulzx/paddleocr-vl.swift)
- **OXR-1.0.** The publisher’s license adds commercial thresholds, online attribution, and a restriction on competing hosted OCR. The vendor runtime targets NVIDIA hardware and its `oxr` architecture is absent from the standard Swift registry. OXR was excluded from measurement. [Vendor model and runtime](https://huggingface.co/SoMarkAI/OXR-1.0) · [Publisher license](https://huggingface.co/SoMarkAI/OXR-1.0/blob/c708407f9d2b4df658f2543d9132b62bb7221df4/LICENSE)
- **TeleOCR.** The publisher labels the checkpoint Apache-2.0. A conversion maintainer published tensor-lineage evidence linking its vision encoder to Qwen2.5-VL-3B-Instruct, whose weights carry a research license. Redistribution rights for those tensors remain unresolved. It ships custom recognition code beyond the `qwen2_5_vl` model type. Exact checkpoint compatibility with Swift is unverified. TeleOCR was excluded from measurement. [Publisher card](https://huggingface.co/XingChen-AGI/TeleOCR) · [Conversion lineage evidence](https://huggingface.co/cstr/TeleOCR-GGUF/commit/1de0119f27f470cfc7ef0be14327f5953730c7e8) · [Qwen weights license](https://huggingface.co/Qwen/Qwen2.5-VL-3B-Instruct/blob/main/LICENSE)

The Apache-2.0 terms on both measured model families permit redistribution of conversions with their applicable license and notices. Downloading a pinned checkpoint at runtime keeps the weights out of the PicoDocs binary.

## Handling Vision backend failures offline

On Apple platforms with Vision, `LocalOCRFallback` uses Vision's ordinary
request and CPU retry before asking a caller-supplied offline service once.
Successful blank recognition, invalid requests, memory errors reported by
Vision and cancellation do not trigger the fallback. Inputs to the fallback
are bounded to 4,000 pixels per side. If both backends fail, the original
error is preserved. A cancellation takes precedence.

For Apple silicon Macs with the optional PicoDocsMLXOCR package and an
already provisioned checkpoint, register a service per host configuration.

```swift
let local = MLXOCRService(modelDirectory: checkpointURL)
let service = LocalOCRFallback(fallback: local)
let registry = DocumentConverterRegistry.default
    .registering(ImageOCRConverter(ocr: service), priority: -1)
    .registering(PDFConverter(ocr: service), priority: -1)
```

Use a trusted local directory accessible to the host. The parameterless MLX
initializer can download weights, so omit it in offline workflows. The base
library contains no MLX dependency. The host controls memory, model lifetime,
file access and whether the injected service is offline. Language hints are
forwarded. LightOnOCR infers language from the image.

Successful fallback sections have extractionMethod `local-fallback-ocr`.
Check `ConverterResult.failedOCRPages` for one-based PDF pages or TIFF frames
that threw while others succeeded. This adds no empty sections to ordinary
exports and does not turn a blank scan into an error. Visual search retains
its metadata sections. If no text survives, ordinary exports still surface
the first recognition error.
