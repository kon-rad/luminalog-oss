import Foundation

struct LocalModelArtifact: Equatable, Sendable {
    let filename: String
    let byteCount: Int64
    let sha256: String
}

struct LocalModelDescriptor: Equatable, Identifiable, Sendable {
    let id: String
    let title: String
    let repository: String
    let revision: String
    let artifacts: [LocalModelArtifact]
    let minimumTextMemoryBytes: UInt64
    let minimumVoiceMemoryBytes: UInt64

    var downloadBytes: Int64 { artifacts.reduce(0) { $0 + $1.byteCount } }
    var requiredFreeBytes: Int64 { downloadBytes + 256 * 1_024 * 1_024 }

    func assetURL(for artifact: LocalModelArtifact) -> URL {
        URL(string: "https://huggingface.co")!
            .appending(path: repository)
            .appending(path: "resolve")
            .appending(path: revision)
            .appending(path: artifact.filename)
    }
}

struct LocalModelCatalog: Sendable {
    let models: [LocalModelDescriptor]

    func model(id: String) throws -> LocalModelDescriptor {
        guard let model = models.first(where: { $0.id == id }) else {
            throw LocalModelError.unknownModel
        }
        return model
    }

    // The model and tokenizer files are an immutable allowlist. The text
    // templates in both pinned tokenizer configs support enable_thinking.
    static let curated = LocalModelCatalog(models: [
        .init(
            id: "qwen3-0.6b-4bit",
            title: "Qwen3 0.6B",
            repository: "Qwen/Qwen3-0.6B-MLX-4bit",
            revision: "173234aa840d113125e9f2271100ddbaf16c9620",
            artifacts: [
                .init(filename: "config.json", byteCount: 988,
                      sha256: "0a07b68f1699472c68859db0fe6b46415c3ea1dee4d842216aadc1d2cda2e9c7"),
                qwen3Tokenizer,
                .init(filename: "tokenizer_config.json", byteCount: 9_689,
                      sha256: "a6389dfe64f259c5626a9b7e6d7e5a152bfe2973eae9b20e362bc450fea09239"),
                .init(filename: "model.safetensors", byteCount: 316_825_742,
                      sha256: "36162e7f72fe3eca308471e55161269e4605ab87d2666ae1f33ef800749c97dd")
            ],
            minimumTextMemoryBytes: 4_500_000_000,
            minimumVoiceMemoryBytes: 5_000_000_000
        ),
        .init(
            id: "qwen3-1.7b-4bit",
            title: "Qwen3 1.7B",
            repository: "mlx-community/Qwen3-1.7B-4bit",
            revision: "3b1b1768f8f8cf8351c712464f906e86c2b8269e",
            artifacts: [
                .init(filename: "config.json", byteCount: 937,
                      sha256: "507a6701220524eb8b283425bf0856a9ae4f21f4052e563896ddd668994b1dc7"),
                qwen3Tokenizer,
                .init(filename: "tokenizer_config.json", byteCount: 9_706,
                      sha256: "253153d0738ceb4c668d2eff957714dd2bea0b56de772a9fdccd96cbf517e6a0"),
                .init(filename: "model.safetensors", byteCount: 968_080_210,
                      sha256: "0e86d9677e519323849eac1bc272caae88567a481ff188c431f70be543d9995f")
            ],
            minimumTextMemoryBytes: 7_000_000_000,
            minimumVoiceMemoryBytes: 9_000_000_000
        ),
        .init(
            id: "lfm2.5-2.6b-4bit",
            title: "LFM2.5 2.6B",
            repository: "mlx-community/LFM2.5-2.6B-4bit",
            revision: "72a08228cf703cd7dc0187abf4edbbd8e935f864",
            artifacts: [
                .init(filename: "config.json", byteCount: 2_377,
                      sha256: "183f59ddf55580609fbc271a2e4025317b4a48daec2c43a9db61d7a3985ba2e3"),
                .init(filename: "tokenizer.json", byteCount: 17_905_598,
                      sha256: "695be7802a0e4b8a81048f0ff5ebb7fc811a0ba5a6be63dbb24deb5a81096f41"),
                .init(filename: "tokenizer_config.json", byteCount: 363,
                      sha256: "11f1de897317b489dd09199284528382eeb17f566398b16e2039bb2266d26b09"),
                .init(filename: "model.safetensors", byteCount: 1_517_625_850,
                      sha256: "c60882ad5ae00906e17b6fe14d1a86d6f63d4e2e2782ea0dced24bb97bef9766")
            ],
            minimumTextMemoryBytes: 5_000_000_000,
            // Experimental: allow 6 GB iPhones while physical call stability is evaluated.
            minimumVoiceMemoryBytes: 5_500_000_000
        ),
        .init(
            id: "smollm3-3b-4bit",
            title: "SmolLM3 3B",
            repository: "mlx-community/SmolLM3-3B-4bit",
            revision: "d3a7e0594d6642dbcfb7d149bed8b0bdf49f95ce",
            artifacts: [
                .init(filename: "config.json", byteCount: 2_394,
                      sha256: "6d0046fc9fc07c74601b25107b8ff96077dc9c63941492f2856743eabc2a3d99"),
                .init(filename: "tokenizer.json", byteCount: 17_208_819,
                      sha256: "7b6a500b662a34eb3f0374db856ba4ad7de4c81040571d78dc0d357238930005"),
                .init(filename: "tokenizer_config.json", byteCount: 50_387,
                      sha256: "59a64b39f05ee0acf7479bbccf99a44d9e481c1a4a494eb03838ae3c35eb29be"),
                .init(filename: "model.safetensors", byteCount: 1_730_051_993,
                      sha256: "d501e6193d7eb84e10d3c377007d1fc4b4b2fa08799dd10fa4f6a75033334a70")
            ],
            minimumTextMemoryBytes: 5_800_000_000,
            minimumVoiceMemoryBytes: 8_000_000_000
        )
    ])

    private static let qwen3Tokenizer = LocalModelArtifact(
        filename: "tokenizer.json", byteCount: 11_422_654,
        sha256: "aeb13307a71acd8fe81861d94ad54ab689df773318809eed3cbe794b4492dae4"
    )
}

enum LocalModelWorkload: Sendable {
    case text, voice

    var maximumOutputTokens: Int {
        switch self {
        case .text: 384
        case .voice: 128
        }
    }

    var maximumContextTokens: Int {
        switch self {
        case .text: 4_096
        case .voice: 2_048
        }
    }
}
