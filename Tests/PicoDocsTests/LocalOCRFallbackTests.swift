#if canImport(Vision)
  import CoreGraphics
  import Foundation
  import Testing
  import Vision
  @testable import PicoDocs

  extension LocalOCRFallback {
    fileprivate init(primary: any OCRService, fallback: any OCRService, defaults: [String]? = nil) {
      self.init(fallback: fallback, defaults: defaults) { image, options, _ in
        try await primary.recognize(in: image, languages: options)
      }
    }
  }

  struct LocalOCRFallbackTests {
    private actor Stub: OCRService {
      enum Outcome: Sendable {
        case success(String)
        case failure(VNErrorCode)
      }
      let outcomes: [Outcome]
      var languagesSeen: [[String]?] = []
      init(_ values: Outcome...) { outcomes = values }
      func recognizeText(in image: CGImage, languages: [String]?) async throws -> String {
        let n = languagesSeen.count
        languagesSeen.append(languages)
        guard n < outcomes.count else { throw PicoDocsError.fileCorrupted }
        switch outcomes[n] {
        case .success(let text): return text
        case .failure(let code): throw NSError(domain: VNErrorDomain, code: code.rawValue)
        }
      }
      func recognize(in image: CGImage, languages: [String]?) async throws -> OCRResult {
        let text = try await recognizeText(in: image, languages: languages)
        return .init(text: text, markdown: text.isEmpty ? nil : "**\(text)**")
      }
    }
    private func image() throws -> CGImage {
      try #require(
        CGContext(
          data: nil, width: 40, height: 40, bitsPerComponent: 8, bytesPerRow: 0,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)?.makeImage())
    }

    @Test func preservesOptionsAndBlankSuccess() async throws {
      let primary = Stub(.success(""), .failure(.operationFailed), .failure(.operationFailed))
      let local = Stub(.success("مرحبا"))
      let ocr = LocalOCRFallback(primary: primary, fallback: local, defaults: ["en-US"])
      let scan = try image()
      let first = try await ocr.recognize(in: scan, languages: nil)
      #expect(first.source == .vision && first.text.isEmpty)
      let second = try await ocr.recognize(in: scan, languages: ["ar-SA"])
      #expect(second.source == .localFallback && second.markdown == "**مرحبا**")
      #expect(await primary.languagesSeen == [["en-US"], ["ar-SA"], ["ar-SA"]])
      #expect(await local.languagesSeen == [["ar-SA"]])
    }

    @Test(arguments: [VNErrorCode.requestCancelled, .invalidImage, .outOfMemory, .invalidOption])
    func doNotRetry(_ code: VNErrorCode) async throws {
      let local = Stub(.success("unused"))
      let ocr = LocalOCRFallback(primary: Stub(.failure(code)), fallback: local)
      do {
        _ = try await ocr.recognizeText(in: image(), languages: nil)
        Issue.record("Unexpected success")
      } catch {
        if code == .requestCancelled {
          #expect(error is CancellationError)
        } else {
          #expect((error as NSError).code == code.rawValue)
        }
      }
      #expect(await local.languagesSeen.isEmpty)
    }

    @Test(arguments: [VNErrorCode.outOfMemory, .invalidOption, .requestCancelled])
    func cpuFailureCanBlockLocalInference(_ code: VNErrorCode) async throws {
      let local = Stub(.success("unused"))
      let service = LocalOCRFallback(fallback: local) { _, _, cpu in
        throw NSError(domain: VNErrorDomain, code: (cpu ? code : .operationFailed).rawValue)
      }
      do {
        _ = try await service.recognizeText(in: image(), languages: nil)
        Issue.record("Unexpected recovery")
      } catch {
        if code == .requestCancelled {
          #expect(error is CancellationError)
        } else {
          #expect((error as NSError).code == VNErrorCode.operationFailed.rawValue)
        }
      }
      #expect(await local.languagesSeen.isEmpty)
    }

    @Test func imageProvenance() async throws {
      let service = LocalOCRFallback(
        primary: Stub(.failure(.internalError), .failure(.internalError)),
        fallback: Stub(.success("Recovered")))
      let result = try await ImageOCRConverter(ocr: service).convert(
        AuthoringTests.png, info: .init(filename: "a.png", detectedFormat: .image))
      #expect(result.sections.first?.metadata["extractionMethod"] == "local-fallback-ocr")
      #expect(result.failedOCRPages == nil)
    }

    #if canImport(PDFKit)
      @Test func partialFailure() async throws {
        let bytes = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 50, height: 50)
        let consumer = try #require(CGDataConsumer(data: bytes as CFMutableData))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<3 {
          context.beginPDFPage(nil)
          context.fill(box)
          context.endPDFPage()
        }
        context.closePDF()
        let service = LocalOCRFallback(
          primary: Stub(
            .success("First"), .failure(.operationFailed), .failure(.operationFailed),
            .failure(.operationFailed), .failure(.operationFailed)),
          fallback: Stub(.failure(.internalError), .success("Third")))
        let output = try await PDFConverter(ocr: service).convert(
          bytes as Data, info: .init(filename: "scan.pdf", detectedFormat: .pdf))
        #expect(output.failedOCRPages == [2])
        #expect(output.sections.map(\.pageRange) == [1...1, 3...3])
        #expect(
          output.sections.compactMap { $0.metadata["extractionMethod"] } == [
            "vision-ocr", "local-fallback-ocr",
          ])
        #expect(
          try JSONDecoder().decode(ConverterResult.self, from: JSONEncoder().encode(output))
            == output)
      }
    #endif
  }
#endif
