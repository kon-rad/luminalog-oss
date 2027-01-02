import Foundation
import CryptoKit

/// Each phrase uses a fresh worker key. Neither the API nor its reverse proxy
/// needs the prompt, words or PCM in cleartext. The worker sees all three.
struct PersonalSpeechPacket {
    struct Request: Encodable {
        let consent = "personal-voice-v1"
        let op: String
        var key: Data?
        var packet: Data?
    }

    let request: Request
    private let responseKey: SymmetricKey

    init(publicKey: Data, owner: String, prompt: Data, text: String) throws {
        guard !owner.isEmpty, prompt.count > 0, prompt.count <= 512_000,
              prompt.count % 4096 == 0, !text.isEmpty, text.utf16.count <= 600 else {
            throw URLError(.badURL)
        }
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey)
        var sender = try HPKE.Sender(recipientKey: recipient,
            ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: Data("argo/pocket/english_2026-10/v1".utf8))
        let size = withUnsafeBytes(of: UInt32(prompt.count).bigEndian) { Data($0) }
        let sealed = try sender.seal(size + prompt + Data(text.utf8),
                                     authenticating: Data(SHA256.hash(data: Data(owner.utf8))))
        request = Request(op: "speak", key: publicKey, packet: sender.encapsulatedKey + sealed)
        responseKey = try sender.exportSecret(context: Data("pcm".utf8), outputByteCount: 32)
    }

    func open(_ data: Data) throws -> Data {
        guard (508...1_440_028).contains(data.count), data.count.isMultiple(of: 2) else {
            throw URLError(.badServerResponse)
        }
        return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: responseKey)
    }
}
