import Foundation
import CryptoKit

/// JSON forms of the two envelopes a vault stores. The cryptography is the
/// app's existing `FieldCipher`, `WrappedKey`, `RecoveryCode` and `MediaCipher`;
/// this file only maps them to and from vault JSON.
enum VaultEnvelope {

    static let ivBytes = 12
    static let tagBytes = 16

    /// Standard padded base64 in canonical form.
    static func decodeBase64(_ json: VaultJSON?) -> Data? {
        guard let text = json?.stringValue, text.utf8.count % 4 == 0 else { return nil }
        var padding = 0
        for byte in text.utf8 {
            let isAlphabet = (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
                || (byte >= 0x30 && byte <= 0x39) || byte == 0x2B || byte == 0x2F
            if byte == 0x3D {
                padding += 1
            } else if !isAlphabet || padding > 0 {
                return nil
            }
        }
        guard padding <= 2, let data = Data(base64Encoded: text) else { return nil }
        // Canonical form only: unused trailing bits must be zero, so every
        // stored character of an envelope is significant.
        return data.base64EncodedString() == text ? data : nil
    }

    /// A field envelope `{ v: 1, alg: "A256GCM", iv, ct, tag }`, or nil when the value is not one.
    static func field(_ json: VaultJSON?) -> EncryptedField? {
        guard
            let object = json?.objectValue,
            object["v"]?.doubleValue == 1,
            object["alg"]?.stringValue == EncryptedField.algorithm,
            let iv = decodeBase64(object["iv"]),
            let ct = decodeBase64(object["ct"]),
            let tag = decodeBase64(object["tag"])
        else { return nil }
        return EncryptedField(iv: iv, ciphertext: ct, tag: tag)
    }

    static func json(_ field: EncryptedField) -> VaultJSON {
        [
            "v": .int(EncryptedField.version),
            "alg": .string(EncryptedField.algorithm),
            "iv": .string(field.iv.base64EncodedString()),
            "ct": .string(field.ciphertext.base64EncodedString()),
            "tag": .string(field.tag.base64EncodedString()),
        ]
    }

    /// A wrapped-key envelope `{ v: 1, iv, ct, tag }`, or nil when the value is not one.
    static func wrappedKey(_ json: VaultJSON?) -> WrappedKey? {
        guard
            let object = json?.objectValue,
            object["v"]?.doubleValue == 1,
            let iv = decodeBase64(object["iv"]), iv.count == ivBytes,
            let ct = decodeBase64(object["ct"]), !ct.isEmpty,
            let tag = decodeBase64(object["tag"]), tag.count == tagBytes
        else { return nil }
        return WrappedKey(iv: iv, ct: ct, tag: tag)
    }

    static func json(_ key: WrappedKey) -> VaultJSON {
        [
            "v": .int(WrappedKey.version),
            "iv": .string(key.iv.base64EncodedString()),
            "ct": .string(key.ct.base64EncodedString()),
            "tag": .string(key.tag.base64EncodedString()),
        ]
    }

    /// The stored bytes of an object that is one field envelope (manifest, segment).
    static func objectBytes(_ field: EncryptedField) -> Data {
        Data(json(field).encodedString().utf8)
    }

    static func fieldFromObjectBytes(_ bytes: Data, what: String) throws -> EncryptedField {
        guard let parsed = try? VaultJSON.parse(bytes) else { throw VaultError.format("\(what) is not JSON") }
        guard let field = field(parsed) else { throw VaultError.format("\(what) is not a field envelope") }
        return field
    }
}

/// An envelope stored next to the context string it was sealed under.
struct VaultSealedField: Equatable {
    let aad: String
    let envelope: EncryptedField

    init(aad: String, envelope: EncryptedField) {
        self.aad = aad
        self.envelope = envelope
    }

    /// Nil unless the value is `{ "aad": string, "env": field envelope }`.
    init?(json: VaultJSON?) {
        guard let aad = json?["aad"]?.stringValue, let envelope = VaultEnvelope.field(json?["env"]) else { return nil }
        self.aad = aad
        self.envelope = envelope
    }

    var json: VaultJSON {
        ["aad": .string(aad), "env": VaultEnvelope.json(envelope)]
    }
}

/// The vault data key: 32 bytes used directly as the AES-256-GCM key.
struct VaultKey {

    let symmetricKey: SymmetricKey
    private let cipher: FieldCipher

    init(_ key: SymmetricKey) throws {
        guard key.bitCount == 256 else {
            throw VaultError.format("Expected a 32-byte key, got \(key.bitCount / 8) bytes")
        }
        self.symmetricKey = key
        self.cipher = FieldCipher(key: key)
    }

    init(rawBytes: Data) throws {
        try self.init(SymmetricKey(data: rawBytes))
    }

    /// The same key as the field cipher the Firestore mapping uses, so its encoders and decoders work on vault records.
    var fieldCipher: FieldCipher { cipher }

    /// Seal a string with `aad` as the GCM additional data.
    func sealEnvelope(_ plaintext: String, aad: String) throws -> EncryptedField {
        try cipher.encrypt(plaintext, context: aad)
    }

    /// Open one envelope. Throws `.integrity` when the tag or the context does not authenticate.
    func openEnvelope(_ envelope: EncryptedField, aad: String) throws -> String {
        guard envelope.iv.count == VaultEnvelope.ivBytes, envelope.tag.count == VaultEnvelope.tagBytes else {
            throw VaultError.format("Bad nonce or tag length (context \(aad))")
        }
        do {
            return try cipher.decrypt(envelope, context: aad)
        } catch {
            throw VaultError.integrity("Envelope does not authenticate (context \(aad))")
        }
    }

    /// Seal a string and keep the context string beside the envelope, as records store it.
    func seal(_ plaintext: String, aad: String) throws -> VaultSealedField {
        VaultSealedField(aad: aad, envelope: try sealEnvelope(plaintext, aad: aad))
    }

    func open(_ field: VaultSealedField) throws -> String {
        try openEnvelope(field.envelope, aad: field.aad)
    }
}

enum VaultHash {
    /// Lowercase hex SHA-256 of the given bytes.
    static func sha256Hex(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    static func isHex64(_ json: VaultJSON?) -> Bool {
        guard let text = json?.stringValue else { return false }
        return isLowerHex(text, count: 64)
    }

    static func isLowerHex(_ text: String, count: Int) -> Bool {
        text.utf8.count == count && text.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    static func randomHex(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<bytes).map { _ in
            let hex = String(UInt8.random(in: .min ... .max, using: &generator), radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }
}
