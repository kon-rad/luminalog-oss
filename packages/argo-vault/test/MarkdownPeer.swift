// Independent interoperability peer for the synthetic Vitest cases only.
// Accepts a random, ephemeral test key and an encrypted head via standard input.
import CryptoKit
import Foundation

struct Envelope: Codable {
    let v: Int
    let alg: String
    let iv, ct, tag: Data
}

struct Head: Codable {
    let revision: Int
    let envelope: Envelope
}

struct Input: Decodable {
    let key: Data
    let vault, id, kind: String
    let head: Head
}

enum PeerError: Error { case invalid }

func edit(_ input: Input) throws -> Head {
    let kind = input.kind
    guard kind == "entry" || kind == "conversation", input.key.count == 32 else { throw PeerError.invalid }
    let path = (kind == "entry" ? "entries/" : "conversations/") + input.id + ".md"
    let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
    func context(_ rev: Int) -> Data {
        Data("argo-md/1|\(input.vault)|\(digest)|\(rev)".utf8)
    }
    let key = SymmetricKey(data: input.key)
    let revision = input.head.revision
    let env = input.head.envelope
    guard env.v == 1, env.alg == "A256GCM", env.iv.count == 12, env.tag.count == 16 else {
        throw PeerError.invalid
    }
    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: env.iv), ciphertext: env.ct, tag: env.tag)
    let bytes = try AES.GCM.open(box, using: key, authenticating: context(revision))
    let parts = bytes.split(separator: 10, maxSplits: 3, omittingEmptySubsequences: false)
    guard parts.count == 4, parts[0] == Data("---".utf8), parts[2] == parts[0],
          var header = try JSONSerialization.jsonObject(with: parts[1]) as? [String: Any],
          header["format"] as? String == "argo-md/1", header["id"] as? String == input.id,
          header["kind"] as? String == kind, let time = header["updatedAtMs"] as? Int
    else { throw PeerError.invalid }
    header["updatedAtMs"] = time + 1
    var body = Data(parts[3])
    if kind == "entry" {
        body.append(Data("\nSwift ✍️".utf8))
    } else {
        guard body.starts(with: Data("<!--argo-message:".utf8)),
              body.suffix(2) == Data("\n\n".utf8) else { throw PeerError.invalid }
        let message = ["id": "swift", "author": "user", "atMs": time + 1] as [String: Any]
        body.append(Data("<!--argo-message:".utf8))
        body.append(try JSONSerialization.data(withJSONObject: message))
        body.append(Data("-->\nSwift ✍️\n\n".utf8))
    }
    var markdown = Data("---\n".utf8)
    markdown.append(try JSONSerialization.data(withJSONObject: header))
    markdown.append(Data("\n---\n".utf8))
    markdown.append(body)
    let next = try AES.GCM.seal(markdown, using: key, authenticating: context(revision + 1))
    return Head(revision: revision + 1, envelope: Envelope(v: 1, alg: "A256GCM",
        iv: Data(next.nonce), ct: next.ciphertext, tag: next.tag))
}

let input = try JSONDecoder().decode(Input.self, from: FileHandle.standardInput.readDataToEndOfFile())
FileHandle.standardOutput.write(try JSONEncoder().encode(edit(input)))
