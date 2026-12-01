import Foundation
import Testing
@testable import ArgoSpeech

@Test func transcriptOnlyHistoryAndAuthenticatedArchive() async throws {
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let restored = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: restored)
    }
    let store = try SpeechHistoryStore(directory: source)
    let audio = try await store.saveAudio(Data("private audio".utf8), format: "m4a", durationSeconds: 1.2)
    let record = SpeechHistoryRecord(
        deviceID: "device-1", rawText: "our go", correctedText: "Argo", engine: "test",
        modelRevision: "rev-1", corrections: [.init(raw: "our go", replacement: "Argo", ruleID: "term-argo", reason: "confirmed alias")],
        audio: audio
    )
    try await store.save(record)
    let stored = try await store.records()
    #expect(stored.count == 1)
    #expect(stored[0].id == record.id)
    #expect(stored[0].rawText == record.rawText)
    #expect(stored[0].correctedText == record.correctedText)
    #expect(stored[0].corrections == record.corrections)
    #expect(stored[0].audio == record.audio)
    #expect(abs(stored[0].createdAt.timeIntervalSince1970 - record.createdAt.timeIntervalSince1970) < 0.001)

    let profile = SpeechContextProfile(locales: ["en-US"], terms: [
        SpeechTerm(id: "term-argo", canonical: "Argo", aliases: ["our go"], locale: "en-US")
    ])
    let key = Data(repeating: 7, count: 32)
    let archive = source.appendingPathComponent("history.argospeech")
    try await SpeechArchive.export(profile: profile, history: store, contents: .profileHistoryAndAudio, to: archive, key: key)
    let bytes = try Data(contentsOf: archive)
    #expect(bytes.range(of: Data("private audio".utf8)) == nil)
    #expect(bytes.range(of: Data("our go".utf8)) == nil)
    let destination = try SpeechHistoryStore(directory: restored)
    await #expect(throws: SpeechArchiveError.authenticationFailed) {
        try await SpeechArchive.import(from: archive, into: destination, key: Data(repeating: 8, count: 32))
    }
    #expect(try await destination.records().isEmpty)
    let imported = try await SpeechArchive.import(from: archive, into: destination, key: key)
    #expect(imported == profile)
    #expect(try await destination.records() == stored)
    #expect(try await destination.readAudio(audio) == Data("private audio".utf8))
}

@Test func transcriptOnlyExportDropsAudioReferencesAndProfileIsIsolated() async throws {
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let restored = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: restored)
    }
    let store = try SpeechHistoryStore(directory: source)
    let audio = try await store.saveAudio(Data([1, 2, 3]), format: "wav", durationSeconds: 1)
    try await store.save(SpeechHistoryRecord(deviceID: "device", rawText: "raw", correctedText: "final", engine: "apple", modelRevision: "system", audio: audio))
    let profile = SpeechContextProfile(locales: ["en-US"])
    let profileURL = source.appendingPathComponent("profile.json")
    try profile.write(to: profileURL)
    let profileBytes = try Data(contentsOf: profileURL)
    #expect(profileBytes.range(of: Data("raw".utf8)) == nil)
    #expect(profileBytes.range(of: Data("audio".utf8)) == nil)

    let key = Data(repeating: 3, count: 32)
    let archive = source.appendingPathComponent("transcripts.argospeech")
    try await SpeechArchive.export(profile: profile, history: store, contents: .profileAndHistory, to: archive, key: key)
    let destination = try SpeechHistoryStore(directory: restored)
    _ = try await SpeechArchive.import(from: archive, into: destination, key: key)
    let records = try await destination.records()
    #expect(records.count == 1)
    #expect(records[0].audio == nil)
    #expect(records[0].rawText == "raw")
}

@Test func deletionRemovesAudioAndTranscript() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SpeechHistoryStore(directory: directory)
    let audio = try await store.saveAudio(Data([4, 5]), format: "wav", durationSeconds: 2)
    let record = SpeechHistoryRecord(deviceID: "device", rawText: "text", correctedText: "text", engine: "apple", modelRevision: "system", audio: audio)
    try await store.save(record)
    try await store.delete(id: record.id)
    #expect(try await store.records().isEmpty)
    await #expect(throws: SpeechHistoryError.missingAudio(audio.id)) {
        try await store.readAudio(audio)
    }
}

@Test func staleRevisionCannotOverwriteHistory() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try SpeechHistoryStore(directory: directory)
    let id = UUID().uuidString
    let newer = SpeechHistoryRecord(id: id, revision: 2, deviceID: "device", rawText: "new", correctedText: "new", engine: "apple", modelRevision: "2")
    try await store.save(newer)
    let stale = SpeechHistoryRecord(id: id, revision: 1, deviceID: "device", rawText: "old", correctedText: "old", engine: "apple", modelRevision: "1")
    await #expect(throws: SpeechHistoryError.staleRevision(id)) { try await store.save(stale) }
    let conflicting = SpeechHistoryRecord(id: id, revision: 2, deviceID: "device", rawText: "conflict", correctedText: "conflict", engine: "apple", modelRevision: "2")
    await #expect(throws: SpeechHistoryError.staleRevision(id)) { try await store.save(conflicting) }
    #expect(try await store.records().first?.rawText == "new")
}

@Test func archiveImportRejectsOccupiedStoreWithoutDeletingData() async throws {
    let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer {
        try? FileManager.default.removeItem(at: source)
        try? FileManager.default.removeItem(at: target)
    }
    let origin = try SpeechHistoryStore(directory: source)
    let destination = try SpeechHistoryStore(directory: target)
    let existing = SpeechHistoryRecord(deviceID: "device", rawText: "keep me", correctedText: "keep me", engine: "apple", modelRevision: "1")
    try await destination.save(existing)
    let archive = source.appendingPathComponent("archive.argospeech")
    let key = Data(repeating: 1, count: 32)
    try await SpeechArchive.export(profile: SpeechContextProfile(locales: ["en-US"]), history: origin, contents: .profileAndHistory, to: archive, key: key)
    await #expect(throws: SpeechArchiveError.destinationNotEmpty) {
        try await SpeechArchive.import(from: archive, into: destination, key: key)
    }
    #expect(try await destination.records().first?.rawText == "keep me")
}
