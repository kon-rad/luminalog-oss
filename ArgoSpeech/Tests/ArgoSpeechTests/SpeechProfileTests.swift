import Foundation
import Testing
@testable import ArgoSpeech

@Test func profileRoundTripAndCorrection() throws {
    let profile = SpeechContextProfile(locales: ["en-US"], terms: [
        SpeechTerm(id: "term-argo", canonical: "Argo", aliases: ["our go", "argot"], locale: "en-US")
    ])
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try profile.write(to: url)
    let imported = try SpeechContextProfile.load(from: url)
    #expect(imported == profile)
    let result = SpeechCorrector.correct("Tell our go, but not our going", using: imported, locale: "en-US")
    #expect(result.rawText == "Tell our go, but not our going")
    #expect(result.correctedText == "Tell Argo, but not our going")
    #expect(result.corrections.count == 1)
    #expect(result.corrections.first?.ruleID == "term-argo")
}

@Test func unconfirmedDisabledAndWrongLocaleRemainUntouched() {
    let profile = SpeechContextProfile(locales: ["en-US", "en-GB"], terms: [
        SpeechTerm(id: "draft", canonical: "Argo", aliases: ["our go"], locale: "en-US", confirmed: false),
        SpeechTerm(id: "disabled", canonical: "Argo", aliases: ["argot"], locale: "en-US", enabled: false),
    ])
    #expect(SpeechCorrector.correct("our go argot", using: profile, locale: "en-US").correctedText == "our go argot")
    #expect(SpeechCorrector.correct("our go", using: profile, locale: "en-GB").correctedText == "our go")
}

@Test func unsupportedProfileRejectedBeforeImport() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(#"{"format":"other","version":1,"locales":["en-US"],"terms":[],"preferences":{"correctionMode":"verbatim"}}"#.utf8).write(to: url)
    #expect(throws: SpeechProfileError.self) { try SpeechContextProfile.load(from: url) }
}

@Test func correctionNeverCascadesIntoReplacement() {
    let profile = SpeechContextProfile(locales: ["en-US"], terms: [
        SpeechTerm(id: "first", canonical: "Argo", aliases: ["our go"], locale: "en-US"),
        SpeechTerm(id: "second", canonical: "Wrong", aliases: ["Argo"], locale: "en-US"),
    ])
    let result = SpeechCorrector.correct("our go", using: profile, locale: "en-US")
    #expect(result.correctedText == "Argo")
    #expect(result.corrections.count == 1)
}

@Test func sharedJSONFixtureCorrectsPortablePhrase() throws {
    let url = try #require(Bundle.module.url(forResource: "profile-v1", withExtension: "json", subdirectory: "Fixtures"))
    let profile = try SpeechContextProfile.load(from: url)
    #expect(SpeechCorrector.correct("our go", using: profile, locale: "en-US").correctedText == "Argo")
}

@Test func ambiguousAliasStaysUnchanged() {
    let profile = SpeechContextProfile(locales: ["en-US"], terms: [
        SpeechTerm(id: "first", canonical: "Argo", aliases: ["our go"], locale: "en-US"),
        SpeechTerm(id: "second", canonical: "Argos", aliases: ["our go"], locale: "en-US"),
    ])
    let result = SpeechCorrector.correct("our go", using: profile, locale: "en-US")
    #expect(result.correctedText == "our go")
    #expect(result.corrections.isEmpty)
}

@Test func sharedCorrectionCasesMatchSwift() throws {
    struct Fixture: Decodable {
        let profile: SpeechContextProfile
        let cases: [Case]
        struct Case: Decodable { let name: String; let input: String; let locale: String; let expected: String }
    }
    let url = try #require(Bundle.module.url(forResource: "correction-cases-v1", withExtension: "json", subdirectory: "Fixtures"))
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    for item in fixture.cases {
        #expect(SpeechCorrector.correct(item.input, using: fixture.profile, locale: item.locale).correctedText == item.expected,
                "Case: \(item.name)")
    }
}
