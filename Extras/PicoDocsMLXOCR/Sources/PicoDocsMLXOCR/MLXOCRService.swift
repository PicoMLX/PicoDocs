#if os(macOS) && arch(arm64)
import CoreGraphics
import CoreImage
import Dispatch
import Foundation
import HuggingFace
import MLXHuggingFace
import MLXLMCommon
import MLXVLM
import PicoDocs
import SwiftSoup
import Tokenizers

/// Text recognition with a LightOnOCR-compatible model on an Apple silicon Mac.
public struct MLXOCRService: OCRService {
    public enum Quantization: String, Sendable {
        case fourBit = "4bit"
        case eightBit = "8bit"
    }

    public enum Failure: Error, Equatable, Sendable {
        case invalidModelDirectory
        case outputTooLarge
    }

    private enum Source: Sendable {
        case hub(modelID: String, revision: String, quantization: Quantization)
        case directory(URL)

        func directory() async throws -> URL {
            switch self {
            case .directory(let url):
                return url
            case .hub(let modelID, let revision, let quantization):
                let folder = quantization.rawValue
                let downloader = #hubDownloader()
                let snapshot = try await downloader.download(
                    id: modelID, revision: revision,
                    matching: ["\(folder)/*.json", "\(folder)/*.safetensors", "\(folder)/*.jinja"],
                    useLatest: false, progressHandler: { _ in }
                )
                return snapshot.appending(component: folder)
            }
        }
    }

    private let cache: ModelCache<ModelContainer>
    private static let executor = InferenceExecutor()
    private static let maximumOutputBytes = 128 * 1024

    /// Download the selected quantized subfolder into the Hugging Face cache on first use.
    public init(
        modelID: String = "prithivMLmods/LightOnOCR-3-0.8B-MLX",
        revision: String = "8b51c20e64c1dec96c34b6c09cadf191c9bbb510",
        quantization: Quantization = .fourBit
    ) {
        self.init(source: .hub(modelID: modelID, revision: revision, quantization: quantization))
    }

    /// Load an existing local checkpoint without contacting the Hub.
    public init(modelDirectory: URL) {
        self.init(source: .directory(modelDirectory))
    }

    private init(source: Source) {
        cache = ModelCache {
            let directory = try await source.directory()
            guard directory.isFileURL,
                  FileManager.default.fileExists(atPath: directory.appending(component: "config.json").path) else {
                throw Failure.invalidModelDirectory
            }
            return try await VLMModelFactory.shared.loadContainer(
                from: directory, using: #huggingFaceTokenizerLoader()
            )
        }
    }

    /// LightOnOCR selects the language from the input image.
    public func recognizeText(in image: CGImage, languages: [String]?) async throws -> String {
        try Self.plainText(await generate(in: image))
    }

    public func recognize(in image: CGImage, languages: [String]?) async throws -> OCRResult {
        let output = try await generate(in: image)
        return OCRResult(text: try Self.plainText(output), markdown: try await Self.structuredMarkdown(output))
    }

    private func generate(in image: CGImage) async throws -> String {
        try await withTaskExecutorPreference(Self.executor) {
            try Task.checkCancellation()
            let model = try await cache.model()
            try Task.checkCancellation()

            let source = CIImage(cgImage: image)
            let scale = min(1, 2048 / max(source.extent.width, source.extent.height))
            let resized = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            let prepared = try await model.prepare(input: UserInput(
                messages: Self.prompt, images: [.ciImage(resized)],
                additionalContext: ["enable_thinking": false]
            ))
            try Task.checkCancellation()

            let events = try await model.generate(input: prepared, parameters: .init(maxTokens: 4096, temperature: 0))
            var output = ""
            var bytes = 0
            for await event in events {
                try Task.checkCancellation()
                guard let chunk = event.chunk else { continue }
                bytes += chunk.utf8.count
                guard bytes <= Self.maximumOutputBytes else { throw Failure.outputTooLarge }
                output += chunk
            }
            try Task.checkCancellation()
            return output
        }
    }

    static let prompt: [MLXLMCommon.Message] = [["role": "user", "content": [["type": "image"]]]]

    static func plainText(_ output: String) throws -> String {
        let text = try modelFragments(output).map { fragment in
            switch fragment {
            case .markdown(let text):
                return text
            case .table(let html):
                return try sanitizedTable(html).text()
            }
        }.joined()
        let section = ConverterResult(sections: [.init(markdown: text)])
        return try DocumentRenderer.render(section, to: .plaintext).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func structuredMarkdown(_ output: String) async throws -> String {
        var markdown = ""
        for fragment in try modelFragments(output) {
            try Task.checkCancellation()
            switch fragment {
            case .markdown(let text):
                markdown += text
            case .table(let html):
                let info = StreamInfo(filename: "ocr-table.html", detectedFormat: .html, enhanceReadability: false)
                let table = try sanitizedTable(html)
                _ = table.outputSettings().prettyPrint(pretty: false)
                do {
                    let converted = try await HTMLConverter().convert(Data(table.outerHtml().utf8), info: info)
                    markdown += "\n\n" + converted.markdown() + "\n\n"
                } catch PicoDocsError.emptyDocument {
                    continue
                }
            }
        }
        return markdown.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sanitizedTable(_ html: String) throws -> SwiftSoup.Document {
        let document = try SwiftSoup.parseBodyFragment(html)
        try document.select("script,style,think").remove()
        return document
    }

    private enum ModelFragment {
        case markdown(String)
        case table(String)
    }

    // Consume code spans and fences before identifying the model's actual HTML
    // fragments. Unrecognized angle-bracket text goes to the Markdown renderer.
    private static func modelFragments(_ output: String) throws -> [ModelFragment] {
        guard output.contains("<") else { return [.markdown(output)] }
        let pattern = #"(?ims)^ {0,3}(?<fence>`{3,}|~{3,})[^\n]*\n.*?(?:^ {0,3}\k<fence>[`~]*[ \t]*$|\z)|(?<!`)(?<ticks>`+)(?!`).*?(?<!`)\k<ticks>(?!`)|<(?<tag>table|script|style|think)\b[^>]*>.*?</\k<tag>\s*>"#
        let regex = try NSRegularExpression(pattern: pattern)
        var cursor = output.startIndex
        var fragments: [ModelFragment] = []
        for match in regex.matches(in: output, range: NSRange(output.startIndex..., in: output)) {
            guard let tag = Range(match.range(withName: "tag"), in: output),
                  let span = Range(match.range, in: output) else { continue }
            fragments.append(.markdown(String(output[cursor..<span.lowerBound])))
            fragments.append(output[tag].lowercased() == "table" ? .table(String(output[span])) : .markdown(" "))
            cursor = span.upperBound
        }
        fragments.append(.markdown(String(output[cursor...])))
        return fragments
    }

    actor ModelCache<Model: Sendable> {
        private let load: @Sendable () async throws -> Model
        private var loaded: Model?
        private var isLoading = false
        private var waiters: [UUID: CheckedContinuation<Model, any Error>] = [:]

        init(load: @escaping @Sendable () async throws -> Model) { self.load = load }

        func model() async throws -> Model {
            try Task.checkCancellation()
            if let loaded { return loaded }

            let id = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    waiters[id] = continuation
                    if !isLoading {
                        isLoading = true
                        Task { await finishLoad() }
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id) }
            }
        }

        private func finishLoad() async {
            let result: Result<Model, any Error>
            do {
                let model = try await load()
                loaded = model
                result = .success(model)
            } catch {
                result = .failure(error)
            }
            isLoading = false
            let waiting = waiters.values
            waiters.removeAll()
            for continuation in waiting { continuation.resume(with: result) }
        }

        private func cancelWaiter(_ id: UUID) {
            waiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
        }
    }

    private final class InferenceExecutor: TaskExecutor {
        private let queue = DispatchQueue(label: "com.picomlx.picodocs.mlx-ocr", qos: .userInitiated)

        func enqueue(_ job: consuming ExecutorJob) {
            let work = UnownedJob(job)
            queue.async {
                work.runSynchronously(on: self.asUnownedTaskExecutor())
            }
        }
    }
}
#endif
