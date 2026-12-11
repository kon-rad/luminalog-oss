import XCTest
@testable import LuminaLog

@MainActor
final class PersonasViewModelTests: XCTestCase {

    private func makeModel(_ personas: [Persona] = PersonaFixtures.all, service: MockPersonaService? = nil) async -> (PersonasViewModel, MockPersonaService) {
        let svc = service ?? MockPersonaService(personas: personas)
        let vm = PersonasViewModel(service: svc)
        await vm.load()
        return (vm, svc)
    }

    func testChipsStartWithAllAndFavoritesThenSevenCategories() async {
        let (vm, _) = await makeModel()
        XCTAssertEqual(Array(vm.chips.prefix(2)), ["All", "Favorites"])
        XCTAssertEqual(Array(vm.chips.dropFirst(2)), PersonaConfig.categories)
        XCTAssertEqual(vm.chips.count, 9)
    }

    func testShortCategoryLabelsPreserveFilteringKeys() {
        XCTAssertEqual(PersonaConfig.shortCategory("Mentors and Coaches"), "Mentors")
        XCTAssertEqual(PersonaConfig.shortCategory("Spiritual and Wellness"), "Spiritual")
        XCTAssertEqual(PersonaConfig.shortCategory("Fictional Characters"), "Fictional")
        XCTAssertEqual(PersonaConfig.shortCategory("Companions"), "Companions")
    }

    func testCategoryFiltering() async {
        let (vm, _) = await makeModel()
        vm.selectedChip = "Fictional Characters"
        XCTAssertEqual(vm.filtered.map(\.id), ["sherlock"])
    }

    func testSortByRatingAndChatsUsesAggregateValues() async {
        var first = PersonaFixtures.curie
        first.isFavorite = true
        first.ratingSum = 9
        first.ratingCount = 2
        first.chatCount = 3
        var second = PersonaFixtures.sherlock
        second.isFavorite = true
        second.ratingSum = 4
        second.ratingCount = 1
        second.chatCount = 12
        let (vm, _) = await makeModel([first, second])
        vm.selectedChip = PersonasViewModel.favoritesChip
        vm.sort = .rating
        XCTAssertEqual(vm.filtered.map(\.id), [first.id, second.id])
        vm.sort = .chats
        XCTAssertEqual(vm.filtered.map(\.id), [second.id, first.id])
    }

    func testFavoritesFiltering() async {
        let (vm, _) = await makeModel()
        vm.selectedChip = PersonasViewModel.favoritesChip
        XCTAssertEqual(vm.filtered.map(\.id), ["marcus-aurelius"])
    }

    func testDefaultShowsAllPersonasWithOrWithoutFavorites() async {
        let (withFavorites, _) = await makeModel()
        XCTAssertEqual(withFavorites.selectedChip, PersonasViewModel.allChip)
        XCTAssertEqual(Set(withFavorites.filtered.map(\.id)), Set(PersonaFixtures.all.map(\.id)))
        let plain = PersonaFixtures.all.map { var p = $0; p.isFavorite = false; return p }
        let (withoutFavorites, _) = await makeModel(plain)
        XCTAssertEqual(withoutFavorites.selectedChip, PersonasViewModel.allChip)
        XCTAssertEqual(withoutFavorites.filtered.count, plain.count)
        withoutFavorites.selectedChip = PersonasViewModel.favoritesChip
        await withoutFavorites.load()
        XCTAssertTrue(withoutFavorites.filtered.isEmpty)
        XCTAssertEqual(withoutFavorites.selectedChip, PersonasViewModel.favoritesChip)
    }

    func testSearchMatchesNameAndTaglineWithinChip() async {
        let (vm, _) = await makeModel()
        vm.selectedChip = "Scientists and Thinkers"
        vm.searchText = "curie"
        XCTAssertEqual(vm.filtered.map(\.id), ["marie-curie"])
        vm.searchText = "laboratory"
        XCTAssertTrue(vm.filtered.isEmpty)
        vm.searchText = "LAB"
        XCTAssertEqual(vm.filtered.map(\.id), ["marie-curie"])
    }

    func testToggleFavoriteIsOptimisticAndCallsService() async {
        let (vm, svc) = await makeModel()
        await vm.toggleFavorite(PersonaFixtures.curie)
        XCTAssertEqual(vm.persona(id: "marie-curie")?.isFavorite, true)
        XCTAssertEqual(svc.favoriteCalls.count, 1)
        XCTAssertEqual(svc.favoriteCalls.first?.isFavorite, true)
        await vm.toggleFavorite(PersonaFixtures.curie)
        XCTAssertEqual(vm.persona(id: "marie-curie")?.isFavorite, false)
        XCTAssertEqual(svc.favoriteCalls.last?.isFavorite, false)
    }

    func testToggleFavoriteRollsBackOnFailure() async {
        let svc = MockPersonaService()
        svc.favoriteError = URLError(.notConnectedToInternet)
        let (vm, _) = await makeModel(service: svc)
        await vm.toggleFavorite(PersonaFixtures.curie)
        XCTAssertEqual(vm.persona(id: "marie-curie")?.isFavorite, false)
        XCTAssertNotNil(vm.favoriteError)
    }

    func testLoadErrorSetsMessage() async {
        let svc = MockPersonaService()
        svc.listError = URLError(.timedOut)
        let (vm, _) = await makeModel(service: svc)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertTrue(vm.personas.isEmpty)
    }
}

@MainActor
final class PersonaDetailViewModelTests: XCTestCase {

    private func defaults() -> UserDefaults {
        let name = "persona.tests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testSharingDefaultsAllOn() {
        let vm = PersonaDetailViewModel(persona: PersonaFixtures.curie, sharingStore: PersonaSharingStore(defaults: defaults()), noticeStore: PersonaNoticeStore(defaults: defaults()))
        XCTAssertEqual(vm.sharing, PersonaSharing(memories: true, journalEntries: true, biography: true))
    }

    func testLegacySharingDefaultsPastConversationsOff() throws {
        let raw = Data(#"{"memories":true,"journalEntries":true,"biography":true}"#.utf8)
        let sharing = try JSONDecoder().decode(PersonaSharing.self, from: raw)
        XCTAssertFalse(sharing.pastConversations)
        XCTAssertTrue(sharing.memories)
    }

    func testPastConversationConsentIsAccountScoped() {
        let store = PersonaSharingStore(defaults: defaults())
        store.save(PersonaSharing(pastConversations: true), for: "curie", accountID: "alice")
        XCTAssertTrue(store.sharing(for: "curie", accountID: "alice").pastConversations)
        XCTAssertFalse(store.sharing(for: "curie", accountID: "bob").pastConversations)
    }

    func testSharingPersistsPerPersona() {
        let d = defaults()
        let store = PersonaSharingStore(defaults: d)
        let vm = PersonaDetailViewModel(persona: PersonaFixtures.curie, sharingStore: store, noticeStore: PersonaNoticeStore(defaults: d))
        vm.sharing.journalEntries = false
        let again = PersonaDetailViewModel(persona: PersonaFixtures.curie, sharingStore: store, noticeStore: PersonaNoticeStore(defaults: d))
        XCTAssertFalse(again.sharing.journalEntries)
        let other = PersonaDetailViewModel(persona: PersonaFixtures.sherlock, sharingStore: store, noticeStore: PersonaNoticeStore(defaults: d))
        XCTAssertTrue(other.sharing.journalEntries)
    }

    func testCompanionDescriptionOmitsCatalogueFooter() {
        let d = defaults()
        var persona = PersonaFixtures.companion
        persona.description = "Hello. A fictional AI companion character from the WenGF app."
        let vm = PersonaDetailViewModel(persona: persona, sharingStore: PersonaSharingStore(defaults: d), noticeStore: PersonaNoticeStore(defaults: d))
        XCTAssertEqual(vm.displayDescription, "Hello.")
    }

    func testAgeGateRequiresOneTimeConfirmation() {
        let d = defaults()
        let vm = PersonaDetailViewModel(persona: PersonaFixtures.companion, sharingStore: PersonaSharingStore(defaults: d), noticeStore: PersonaNoticeStore(defaults: d))
        XCTAssertEqual(vm.decide(), .needsAgeConfirmation)
        guard case .proceed(let ctx) = vm.confirmAge() else { return XCTFail("expected proceed") }
        XCTAssertEqual(ctx.persona.id, "mia")
        guard case .proceed = vm.decide() else { return XCTFail("expected proceed after confirmation") }
    }

    func testNonGatedPersonaProceedsImmediately() {
        let d = defaults()
        let vm = PersonaDetailViewModel(persona: PersonaFixtures.curie, sharingStore: PersonaSharingStore(defaults: d), noticeStore: PersonaNoticeStore(defaults: d))
        guard case .proceed = vm.decide() else { return XCTFail("expected proceed") }
    }
}
