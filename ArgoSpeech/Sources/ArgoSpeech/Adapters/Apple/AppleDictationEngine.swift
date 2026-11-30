import AVFoundation
import Foundation
import Speech

/// Apple's local dictation model. This adapter never uses SFSpeechRecognizer's network fallback.
@available(iOS 26, macOS 26, *)
public actor AppleDictationEngine: SpeechRecognitionEngine {
    public nonisolated let id = "apple-dictation"
    public nonisolated let capabilities = SpeechEngineCapabilities(
        batch: true, streaming: true, contextualBiasing: true, wordTimings: false
    )

    private let locale: Locale
    private var prepared = false

    public init(locale: Locale = Locale(identifier: "en-US")) {
        self.locale = locale
    }

    public func prepare() async throws {
        guard await DictationTranscriber.supportedLocale(equivalentTo: locale) != nil else {
            throw AppleDictationError.unsupportedLocale
        }
        let module = DictationTranscriber(locale: locale, preset: .longDictation)
        let status = await AssetInventory.status(forModules: [module])
        guard status != .unsupported else { throw AppleDictationError.unsupportedLocale }
        if status != .installed {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                try await request.downloadAndInstall()
            }
            // The asset can become installed between status and request. Apple
            // returns nil in that case; check its final state before proceeding.
            guard await AssetInventory.status(forModules: [module]) == .installed else {
                throw AppleDictationError.modelUnavailable
            }
        }
        prepared = true
    }

    public func transcribe(file: URL, context: SpeechContextProfile?) async throws -> SpeechResult {
        if !prepared { try await prepare() }
        let audioFile = try AVAudioFile(forReading: file)
        let module = DictationTranscriber(locale: locale, preset: .longDictation)
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.setContext(analysisContext(context))
        let collector = Task {
            var phrases: [String] = []
            var segments: [SpeechSegment] = []
            for try await result in module.results {
                guard result.isFinal else { continue }
                let text = String(result.text.characters)
                phrases.append(text)
                let range = result.range
                segments.append(SpeechSegment(
                    text: text,
                    startSeconds: range.start.seconds.isFinite ? range.start.seconds : nil,
                    endSeconds: range.end.seconds.isFinite ? range.end.seconds : nil
                ))
            }
            return (phrases, segments)
        }
        let phrases: [String]
        let segments: [SpeechSegment]
        do {
            try await analyzer.start(inputAudioFile: audioFile, finishAfterFile: true)
            (phrases, segments) = try await collector.value
        } catch {
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            throw error
        }
        let raw = phrases.joined(separator: " ")
        let corrected = SpeechCorrector.correct(raw, using: context, locale: locale.identifier)
        return SpeechResult(rawText: raw, correctedText: corrected.correctedText,
                            language: locale.identifier, segments: segments, engineID: id,
                            modelRevision: ProcessInfo.processInfo.operatingSystemVersionString,
                            corrections: corrected.corrections)
    }

    public func startStream(context: SpeechContextProfile?) async throws -> any SpeechStream {
        if !prepared { try await prepare() }
        let module = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        let analyzer = SpeechAnalyzer(modules: [module])
        try await analyzer.setContext(analysisContext(context))
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw AppleDictationError.modelUnavailable
        }
        try await analyzer.prepareToAnalyze(in: format)
        return AppleDictationStream(analyzer: analyzer, module: module, format: format,
                                   locale: locale, context: context)
    }

    private func analysisContext(_ profile: SpeechContextProfile?) -> AnalysisContext {
        let result = AnalysisContext()
        let terms = profile?.activeTerms(locale: locale.identifier, limit: 64) ?? []
        result.contextualStrings[.general] = terms.flatMap { [$0.canonical] + $0.aliases }.prefix(128).map { $0 }
        return result
    }
}

@available(iOS 26, macOS 26, *)
public enum AppleDictationError: Error, Sendable {
    case unsupportedLocale
    case modelUnavailable
    case unsupportedAudioFormat
    case streamFinished
}

@available(iOS 26, macOS 26, *)
private actor AppleDictationStream: SpeechStream {
    nonisolated let results: AsyncThrowingStream<SpeechResult, Error>
    private let resultContinuation: AsyncThrowingStream<SpeechResult, Error>.Continuation
    private let inputContinuation: AsyncThrowingStream<AnalyzerInput, Error>.Continuation
    private let analyzer: SpeechAnalyzer
    private let format: AVAudioFormat
    private var finished = false
    private var analysisTask: Task<Void, Never>?
    private var resultTask: Task<Void, Never>?

    init(analyzer: SpeechAnalyzer, module: DictationTranscriber, format: AVAudioFormat,
         locale: Locale, context: SpeechContextProfile?) {
        self.analyzer = analyzer
        self.format = format
        var output: AsyncThrowingStream<SpeechResult, Error>.Continuation!
        results = AsyncThrowingStream { output = $0 }
        resultContinuation = output
        var input: AsyncThrowingStream<AnalyzerInput, Error>.Continuation!
        let inputSequence = AsyncThrowingStream<AnalyzerInput, Error> { input = $0 }
        inputContinuation = input
        let resultOutput = output!
        resultTask = Task {
            do {
                for try await phrase in module.results {
                    let raw = String(phrase.text.characters)
                    let corrected = SpeechCorrector.correct(raw, using: context, locale: locale.identifier)
                    resultOutput.yield(SpeechResult(
                        rawText: raw, correctedText: corrected.correctedText, language: locale.identifier,
                        segments: [SpeechSegment(text: raw)], engineID: "apple-dictation",
                        modelRevision: ProcessInfo.processInfo.operatingSystemVersionString,
                        corrections: corrected.corrections
                    ))
                }
                resultOutput.finish()
            } catch {
                resultOutput.finish(throwing: error)
            }
        }
        analysisTask = Task {
            do {
                _ = try await analyzer.analyzeSequence(inputSequence)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                resultOutput.finish(throwing: error)
            }
        }
    }

    func feed(samples: [Float], sampleRate: Int) async throws {
        guard !finished else { throw AppleDictationError.streamFinished }
        guard sampleRate > 0, let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1,
            interleaved: false
        ) else { throw AppleDictationError.unsupportedAudioFormat }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                           frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else {
            throw AppleDictationError.unsupportedAudioFormat
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channel.update(from: base, count: samples.count)
        }
        let target: AVAudioPCMBuffer
        if inputFormat.isEqual(format) { target = buffer }
        else {
            guard let converter = AVAudioConverter(from: inputFormat, to: format),
                  let converted = AVAudioPCMBuffer(
                    pcmFormat: format,
                    frameCapacity: AVAudioFrameCount(Double(samples.count) * format.sampleRate /
                                                Double(sampleRate)) + 64
                  ) else { throw AppleDictationError.unsupportedAudioFormat }
            var conversionError: NSError?
            var supplied = false
            let conversionStatus = converter.convert(to: converted, error: &conversionError) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return buffer
            }
            if let conversionError { throw conversionError }
            guard conversionStatus != .error else { throw AppleDictationError.unsupportedAudioFormat }
            target = converted
        }
        inputContinuation.yield(AnalyzerInput(buffer: target))
    }

    func finish() async throws {
        guard !finished else { return }
        finished = true
        inputContinuation.finish()
        await analysisTask?.value
        await resultTask?.value
    }
}
