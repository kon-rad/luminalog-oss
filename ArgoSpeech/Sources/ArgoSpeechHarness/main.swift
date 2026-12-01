import ArgoSpeech
import Foundation

@main
struct ArgoSpeechHarness {
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            print("usage: argo-speech apple <audio-file> [profile.json] | cpp <audio-file> [profile.json]")
            return
        }
        let file = URL(fileURLWithPath: args[2])
        let profile = args.count > 3 ? try SpeechContextProfile.load(from: URL(fileURLWithPath: args[3])) : nil
        let engine: any SpeechRecognitionEngine
        switch args[1] {
        case "apple":
            if #available(macOS 26, *) {
                engine = AppleDictationEngine()
            } else {
                print("Apple DictationTranscriber requires macOS 26")
                return
            }
        case "cpp":
            #if ARGOSPEECH_HAS_TRANSCRIBE_CPP
            let models = ProcessInfo.processInfo.environment["ARGOSPEECH_MODEL_DIRECTORY"]
                .map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
                    .appendingPathComponent("ArgoSpeech/Models")
            engine = TranscribeCppEngine(store: SpeechModelStore(directory: models))
            #else
            print("Build with ARGOSPEECH_TRANSCRIBE_CPP_PACKAGE to enable transcribe.cpp")
            return
            #endif
        default:
            print("Unknown engine: \(args[1])")
            return
        }
        let service = try ArgoSpeechService(engines: [engine], profile: profile)
        try await service.prepare(engine: engine.id)
        let result = try await service.transcribe(file: file)
        print("engine: \(result.engineID) \(result.modelRevision)")
        print("raw: \(result.rawText)")
        print("final: \(result.correctedText)")
    }
}
