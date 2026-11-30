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

    private let cache: ModelCache
    private static let executor = InferenceExecutor()
    private static let maximumOutputBytes = 128 * 1024

    /// Download the selected quantized subfolder into the Hugging Face cache on first use.
    public init(
        modelID: String = "prithivMLmods/LightOnOCR-3-0.8B-MLX",
        revision: String = "8b51c20e64c1dec96c34b6c09cadf191c9bbb510",
        quantization: Quantization = .fourBit
    ) {
        cache = ModelCache(source: .hub(modelID: modelID, revision: revision, quantization: quantization))
    }

    /// Load an existing local checkpoint without contacting the Hub.
    public init(modelDirectory: URL) {
        cache = ModelCache(source: .directory(modelDirectory))
    }

    /// LightOnOCR selects the language from the input image.
    public func recognizeText(in image: CGImage, languages: [String]?) async throws -> String {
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
            return try Self.plainText(output)
        }
    }

    static let prompt: [MLXLMCommon.Message] = [["role": "user", "content": [["type": "image"]]]]

    static func plainText(_ output: String) throws -> String {
        let section = ConverterResult(sections: [.init(markdown: output)])
        let rendered = try DocumentRenderer.render(section, to: .plaintext)
        guard rendered.contains("<") else { return rendered.trimmingCharacters(in: .whitespacesAndNewlines) }
        let document = try SwiftSoup.parseBodyFragment(rendered)
        try document.select("script,style,think").remove()
        return try document.text()
    }

    private actor ModelCache {
        let source: Source
        var loaded: ModelContainer?
        var loading: Task<ModelContainer, any Error>?

        init(source: Source) { self.source = source }

        func model() async throws -> ModelContainer {
            if let loaded { return loaded }
            if let loading { return try await loading.value }

            let task = Task {
                let directory = try await source.directory()
                guard directory.isFileURL,
                      FileManager.default.fileExists(atPath: directory.appending(component: "config.json").path) else {
                    throw Failure.invalidModelDirectory
                }
                return try await VLMModelFactory.shared.loadContainer(
                    from: directory, using: #huggingFaceTokenizerLoader()
                )
            }
            loading = task
            defer { loading = nil }
            let container = try await task.value
            loaded = container
            return container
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
