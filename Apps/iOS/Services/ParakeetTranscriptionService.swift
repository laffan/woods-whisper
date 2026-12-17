import Foundation
import AVFoundation
import WoodsWhisperKit

#if canImport(FluidAudio)
import FluidAudio
#endif

/// Parakeet TDT v3 (CoreML / ANE) transcription via the FluidAudio package.
///
/// Uses the mature `AsrModels` + `AsrManager` API with the multilingual
/// `parakeet-tdt-0.6b-v3` CoreML models (the same path most shipping FluidAudio apps use,
/// and more reliable than the newer "unified offline" int8 models). `downloadAndLoad`
/// fetches the models once; afterwards everything is offline. Batch transcription needs a
/// `TdtDecoderState`, created per call via `TdtDecoderState.make(decoderLayers:)`.
///
/// Runs only on iOS/iPadOS; on the Watch the methods throw `.unsupportedPlatform`, so this
/// type compiles everywhere without pulling in the models.
///
/// One of the engines behind `SpeechTranscriptionCoordinator`; conforms to the internal
/// `SpeechModelBackend` rather than the public `TranscriptionService` (the coordinator presents
/// the switchable public surface). Only handles the Parakeet variant, so it ignores the model
/// argument beyond the coordinator already having routed Parakeet selections here.
public final class ParakeetTranscriptionService: SpeechModelBackend {

    #if canImport(FluidAudio)
    private var manager: AsrManager?
    #endif

    public init() {}

    public var isReady: Bool {
        get async {
            #if canImport(FluidAudio)
            return manager != nil
            #else
            return false
            #endif
        }
    }

    public func unload() {
        #if canImport(FluidAudio)
        manager = nil
        #endif
    }

    public func prepare(model: SpeechModel,
                        progress: (@Sendable (WoodsWhisperKit.DownloadProgress) -> Void)? = nil) async throws {
        #if canImport(FluidAudio)
        wwLog("Speech model download starting: \(model.rawValue)", .model)
        let throttle = ProgressThrottle(label: "Speech model")
        let stall = DownloadStallMonitor(label: "Speech model")
        stall.start()
        defer { stall.stop() }
        do {
            // Downloads on first run (re-running resumes already-fetched files), then loads
            // from local cache (offline). Progress reports file-count phases.
            let models = try await AsrModels.downloadAndLoad(version: .v3) { dp in
                let detail = Self.detail(for: dp.phase)
                stall.update(dp.fractionCompleted)
                throttle.report(fraction: dp.fractionCompleted, detail: detail)
                progress?(WoodsWhisperKit.DownloadProgress(fractionCompleted: dp.fractionCompleted, detail: detail))
            }
            wwLog("Speech model files present — loading into AsrManager…", .model)
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            self.manager = manager
            wwLog("Speech model (Parakeet TDT v3) loaded into memory", .model)
        } catch {
            wwLog("Speech model download failed: \(describeDownloadError(error))", .error)
            throw TranscriptionError.underlying(error)
        }
        #else
        throw TranscriptionError.unsupportedPlatform
        #endif
    }

    #if canImport(FluidAudio)
    private static func detail(for phase: FluidAudio.DownloadPhase) -> String? {
        switch phase {
        case .listing: return "listing files"
        case .downloading(let completed, let total): return total > 0 ? "files \(completed)/\(total)" : "downloading"
        case .compiling(let name): return name.isEmpty ? "compiling" : "compiling \(name)"
        @unknown default: return nil
        }
    }
    #endif

    public func transcribe(audioFileAt url: URL) async throws -> TranscriptionResult {
        #if canImport(FluidAudio)
        let samples = try Self.readMonoSamples(from: url)        // [Float] @16 kHz
        return try await transcribe(samples: samples)
        #else
        throw TranscriptionError.unsupportedPlatform
        #endif
    }

    public func transcribe(samples: [Float]) async throws -> TranscriptionResult {
        #if canImport(FluidAudio)
        guard let manager else { throw TranscriptionError.modelsNotPrepared }
        // Parakeet refuses anything under 300 ms outright, and the refusal comes back as an opaque
        // "Invalid audio data provided". Caught here, it's a clip with nothing in it rather than
        // something that went wrong.
        guard samples.count >= Transcription.minimumSampleCount else {
            throw TranscriptionError.audioTooShort
        }
        let started = Date()
        do {
            // Fresh decoder state per batch transcription (mirrors FluidAudio's own usage).
            var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
            let result = try await manager.transcribe(samples, decoderState: &state)
            return TranscriptionResult(
                text: result.text,
                detectedLanguage: nil,
                duration: Date().timeIntervalSince(started)
            )
        } catch {
            throw TranscriptionError.underlying(error)
        }
        #else
        throw TranscriptionError.unsupportedPlatform
        #endif
    }

    /// Decode an audio file to mono 16 kHz `Float` PCM samples (Parakeet's expected input).
    /// We already record at 16 kHz mono, so this is usually a straight read.
    static func readMonoSamples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 16_000,
                                         channels: 1,
                                         interleaved: false)!

        guard let converter = AVAudioConverter(from: file.processingFormat, to: targetFormat) else {
            throw TranscriptionError.audioReadFailed(url)
        }

        let sourceFrameCount = AVAudioFrameCount(file.length)
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                 frameCapacity: sourceFrameCount) else {
            throw TranscriptionError.audioReadFailed(url)
        }
        try file.read(into: inputBuffer)

        let ratio = targetFormat.sampleRate / file.processingFormat.sampleRate
        let outCapacity = AVAudioFrameCount(Double(inputBuffer.frameLength) * ratio) + 1024
        guard let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat,
                                                  frameCapacity: outCapacity) else {
            throw TranscriptionError.audioReadFailed(url)
        }

        var consumed = false
        var conversionError: NSError?
        converter.convert(to: outputBuffer, error: &conversionError) { _, status in
            if consumed { status.pointee = .noDataNow; return nil }
            consumed = true
            status.pointee = .haveData
            return inputBuffer
        }
        if let conversionError { throw TranscriptionError.underlying(conversionError) }

        guard let channel = outputBuffer.floatChannelData?[0] else {
            throw TranscriptionError.audioReadFailed(url)
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(outputBuffer.frameLength)))
    }
}
