import Testing
@testable import ArgoSpeech

@Test func fuzzySuggestionsNeverChangeTranscript() {
    let profile = SpeechContextProfile(locales: ["en-US"], terms: [
        SpeechTerm(id: "argo", canonical: "Argo", locale: "en-US")
    ])
    let suggestions = SpeechSuggestionFinder.suggest(in: "I said Argoo today", profile: profile, locale: "en-US")
    #expect(suggestions.contains { $0.termID == "argo" && $0.observed == "Argoo" })
    #expect(SpeechCorrector.correct("Argoo", using: profile, locale: "en-US").correctedText == "Argoo")
}

@Test func unrelatedAndUnconfirmedTermsNotSuggested() {
    let profile = SpeechContextProfile(locales: ["en-US"], terms: [
        SpeechTerm(id: "draft", canonical: "Argo", locale: "en-US", confirmed: false)
    ])
    #expect(SpeechSuggestionFinder.suggest(in: "Argoo", profile: profile, locale: "en-US").isEmpty)
}

@Test func repeatedSmallEditSuggestsOnlyAfterThreshold() {
    var collector = SpeechEditSuggestionCollector()
    #expect(collector.observe(raw: "I use our go", edited: "I use Argo") == nil)
    #expect(collector.observe(raw: "I use our go", edited: "I use Argo") == nil)
    let suggestion = collector.observe(raw: "I use our go", edited: "I use Argo")
    #expect(suggestion == .init(raw: "our go", replacement: "Argo", observations: 3))
    #expect(collector.observe(raw: "I use our go", edited: "I use Argo") == nil)
}

@Test func largeRewriteNeverLearnsTerm() {
    var collector = SpeechEditSuggestionCollector(repetitionsRequired: 2)
    let rewrite = collector.observe(raw: "one two three four five", edited: "six seven eight nine ten")
    #expect(rewrite == nil)
}
