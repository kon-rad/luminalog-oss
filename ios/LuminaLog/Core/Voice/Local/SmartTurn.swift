import CoreML
import CryptoKit
import Foundation
import OSLog

/// Pipecat Smart Turn v3.2, Core ML port by aufklarer. Runs only on candidate pauses.
/// The download contains public model files only. No audio enters the downloader.
actor SmartTurn {
    static let shared = SmartTurn()
    private var model: MLModel?
    private var loading = false
    private static let revision = "75f069717f500947195fa1945c46ddb472559cff"
    private static let files = [
        "analytics/coremldata.bin": "1646746d0029e78d26be065e62602d4f89e51013ec238b653adf7d7d21057f89",
        "coremldata.bin": "9245ac99889c9d738cba6c89da9e851fd16488bf8effbc15a109d06b401c9383",
        "model.mil": "41a6d9ac0f7d01d738e56ecdf4435e55f139591541b7cf1a4dba6b9ce2f1c9ef",
        "weights/weight.bin": "b6295316741a0149e1fcab7cdf030e1b9bfb0eef778207accee91a2a9703a39c"
    ]

    func prepare() async {
        guard model == nil, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let folder = URL.cachesDirectory.appending(path: Self.revision + ".mlmodelc")
            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            for (path, digest) in Self.files {
                let file = folder.appending(path: path)
                if let data = try? Data(contentsOf: file), Self.hash(data) == digest { continue }
                let base = "https://huggingface.co/aufklarer/Smart-Turn-v3.2-CoreML/resolve/"
                guard let remote = URL(string: base + Self.revision + "/smart_turn.mlmodelc/" + path) else {
                    throw URLError(.badURL)
                }
                let (data, response) = try await session.data(from: remote)
                guard (response as? HTTPURLResponse)?.statusCode == 200, Self.hash(data) == digest else {
                    throw URLError(.cannotDecodeContentData)
                }
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
            }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = .cpuOnly
            model = try MLModel(contentsOf: folder, configuration: configuration)
        } catch {
            Logger(subsystem: "com.konradgnat.luminalog", category: "voice")
                .notice("Smart Turn unavailable. Using silence timing.")
        }
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func completion(_ samples: [Float]) throws -> Float? {
        guard let model, !Task.isCancelled else { return nil }
        let count = 128_000
        let input = try MLMultiArray(shape: [1, NSNumber(value: count)], dataType: .float32)
        let tail = samples.suffix(count)
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            guard let start = buffer.baseAddress else { return }
            start.update(repeating: 0, count: count - tail.count)
            tail.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    start.advanced(by: count - tail.count).update(from: base, count: tail.count)
                }
            }
        }
        let features = try MLDictionaryFeatureProvider(dictionary: ["audio": input])
        let result = try model.prediction(from: features)
        return result.featureValue(for: "probability")?.multiArrayValue?[0].floatValue
    }
}
