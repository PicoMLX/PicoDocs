#if canImport(Vision)
import Foundation
import Testing
import Vision
import CoreML
@testable import PicoDocs

@Suite("Vision OCR recovery")
struct VisionRecoveryTests {
    private enum BackendError: Error { case initializationFailed, cpuFailed }

    @Test func recoveryPreservesRecognitionOptions() throws {
        let initial = VNRecognizeTextRequest()
        initial.recognitionLevel = .accurate
        initial.recognitionLanguages = ["en-US"]
        let devices = try initial.supportedComputeStageDevices
        guard devices[.main]?.contains(where: {
            if case .cpu = $0 { return true }
            return false
        }) == true else { return }
        let request = try VisionOCRService.cpuRequest(languages: ["en-US"])
        #expect(request.recognitionLanguages == ["en-US"])
        #expect(request.recognitionLevel == .accurate)
        #expect(request.usesLanguageCorrection)
        guard case .cpu? = request.computeDevice(for: .main) else {
            Issue.record("Expected CPU selection for the recognition stage")
            return
        }
    }

    @Test func successIncludingBlankScansDoesNotRetry() async throws {
        var attempts: [Bool] = []
        let result = try await VisionOCRService.withCPUFallback { cpu in
            attempts.append(cpu)
            return ""
        }
        #expect(result.isEmpty)
        #expect(attempts == [false])
    }

    @Test func backendFailureUsesCPUOnce() async throws {
        var attempts: [Bool] = []
        let result = try await VisionOCRService.withCPUFallback { cpu in
            attempts.append(cpu)
            if !cpu { throw BackendError.initializationFailed }
            return "العربي"
        }
        #expect(attempts == [false, true])
        #expect(result == "العربي")
    }

    @Test func bothAttemptsFailPreservesFirstError() async {
        var attempts: [Bool] = []
        do {
            _ = try await VisionOCRService.withCPUFallback { cpu in
                attempts.append(cpu)
                if cpu { throw BackendError.cpuFailed }
                throw BackendError.initializationFailed
            }
            Issue.record("Unexpected recognition success")
        } catch {
            #expect(error as? BackendError == .initializationFailed)
        }
        #expect(attempts == [false, true])
    }

    @Test(arguments: [VNErrorCode.invalidImage, .invalidOption, .outOfMemory, .requestCancelled])
    func invalidOrCancelledRequestsStop(_ code: VNErrorCode) async {
        var attempts = 0
        do {
            _ = try await VisionOCRService.withCPUFallback { _ in
                attempts += 1
                throw NSError(domain: VNErrorDomain, code: code.rawValue)
            }
            Issue.record("Unexpected recognition success")
        } catch {
            #expect((error as NSError).code == code.rawValue)
        }
        #expect(attempts == 1)
    }

    @Test func cancelledTaskDoesNotStartFallback() async {
        let task = Task {
            try await VisionOCRService.withCPUFallback { cpu in
                #expect(!cpu)
                withUnsafeCurrentTask { $0?.cancel() }
                throw BackendError.initializationFailed
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func cancellationDuringFallbackSurvives() async {
        await #expect(throws: CancellationError.self) {
            try await VisionOCRService.withCPUFallback { cpu in
                if cpu { throw CancellationError() }
                throw NSError(domain: VNErrorDomain, code: VNErrorCode.internalError.rawValue)
            }
        }
    }
}
#endif
