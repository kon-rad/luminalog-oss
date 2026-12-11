import Foundation
import SwiftUI
import UIKit

/// A stable, owner-accepted entity. Candidate-local IDs must never be used as
/// this identifier and equal display names do not imply equal identities.
struct GraphReviewAcceptedEntity: Equatable, Identifiable {
    let id: UUID
    let name: String
    let kind: String
    /// Optional factual context to help distinguish same-name identities.
    let context: String?
}

enum GraphReviewDisambiguation {
    private static func normalized(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// Same-name choices are unavailable until every identity has distinct,
    /// nonempty factual context. An internal UUID alone cannot help an owner
    /// decide which person or project a source actually refers to.
    static func selectable(_ entities: [GraphReviewAcceptedEntity], kind: String) -> [GraphReviewAcceptedEntity] {
        let candidates = entities.filter { $0.kind == kind }
        let groups = Dictionary(grouping: candidates) { normalized($0.name) }
        return candidates.filter { entity in
            guard let group = groups[normalized(entity.name)], group.count > 1 else { return true }
            let contexts = group.map { normalized($0.context ?? "") }
            return contexts.allSatisfy { !$0.isEmpty } && Set(contexts).count == group.count
        }
    }
}

struct GraphReviewIdentity: Equatable {
    let scope: KnowledgeGraphScope
    let sourceID: String
    let sourceRevision: Int64
    /// Digest of the ordered genuine source passages, computed by the provider.
    let sourceDigest: String
    /// Changes with the candidate record or its owner decision state.
    let candidateRevision: String
    /// Changes on source permission or owner-session invalidation.
    let permissionRevision: String
    /// Optional for decoding legacy in-memory fixtures; absent cannot authorize use.
    var sourceGeneration: Int64? = nil
}

struct GraphReviewSnapshot {
    let identity: GraphReviewIdentity
    let sourceTitle: String
    /// Genuine source passages, not speaker labels parsed out of model text.
    let source: GraphCandidateSource
    let record: GraphCandidateRecord
    let acceptedEntities: [GraphReviewAcceptedEntity]
    /// Two matching authoritative reads, supplied only by a fenced provider.
    var datedSource: GraphEvidenceSource? = nil
    /// Current owner facts independently verified to cite this source.
    var citingFacts: [GraphReviewCitingFact] = []
}

struct GraphReviewCitingFact: Equatable, Identifiable {
    let id: String
    let statement: String
}

struct GraphReviewRecordedPassage: Equatable {
    let id: String
    let digest: String
    let recordedAt: Date

    static func unique(in source: GraphEvidenceSource?, excerpt: String) -> Self? {
        guard let source, !excerpt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let matches = source.passages.filter { $0.text.contains(excerpt) }
        guard matches.count == 1, let passage = matches.first, let date = passage.recordedAt,
              let digest = try? source.recordedPassageDigest(id: passage.id) else { return nil }
        return Self(id: passage.id, digest: digest, recordedAt: date)
    }
}

enum GraphReviewEntityChoice {
    /// The provider creates a fresh stable ID; the mention ID stays local.
    case createNew
    /// This choice is explicit; name equality never makes an identity match.
    case existing(UUID)
}

@MainActor
protocol GraphReviewObservation: AnyObject {
    func cancel()
}

/// This provider must obtain genuine user-role passages from the authoritative
/// source, enforce current account/source/permission generation and persist
/// decisions with expected-revision CAS. It must invalidate observed changes
/// synchronously and fence in-flight decisions at the durable commit boundary.
/// A recorded passage must come from matching authoritative reads, and the
/// provider must persist its ID and digest only after validating them again
/// against the source inside the acceptance transaction.
/// Do not install a provider until all of those guarantees are implemented.
@MainActor
protocol GraphSuggestionReviewProvider: AnyObject {
    /// Apply while account, source, candidate, fact and owner observation fences are held.
    func publishCapture(apply: @MainActor (GraphReviewSnapshot) throws -> Void) async throws
    func validate(_ identity: GraphReviewIdentity) throws
    func observeInvalidation(_ handler: @escaping @MainActor () -> Void) -> any GraphReviewObservation
    func acceptMention(expected: GraphReviewIdentity, mentionID: String,
                       choice: GraphReviewEntityChoice) async throws
    func acceptRelationship(expected: GraphReviewIdentity, relationshipIndex: Int,
                            subjectID: UUID, objectID: UUID, assertionID: String,
                            recordedPassage: GraphReviewRecordedPassage?) async throws
}

enum GraphReviewError: Error { case invalidSnapshot, staleSelection }

@MainActor
final class GraphSuggestionReviewModel: ObservableObject {
    enum State: Equatable { case loading, ready, locked, failed }
    @Published private(set) var state: State = .loading
    @Published private(set) var snapshot: GraphReviewSnapshot?
    @Published private(set) var isSaving = false
    @Published private(set) var decisionFailed = false

    private let provider: any GraphSuggestionReviewProvider
    private var observation: (any GraphReviewObservation)?
    private var lockObserver: NSObjectProtocol?
    private var generation = UUID()

    init(provider: any GraphSuggestionReviewProvider) {
        self.provider = provider
        observation = provider.observeInvalidation { [weak self] in self?.invalidate() }
        lockObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.invalidate() } }
    }

    deinit { if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) } }

    func reload() async {
        if observation == nil { observation = provider.observeInvalidation { [weak self] in self?.invalidate() } }
        let request = UUID(); generation = request
        snapshot = nil; state = .loading; decisionFailed = false
        do {
            try await provider.publishCapture { value in
                guard !Task.isCancelled, generation == request else { throw CancellationError() }
                try validate(value)
                snapshot = value; state = .ready
            }
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            snapshot = nil; state = .failed
        }
    }

    func invalidate() {
        generation = UUID(); snapshot = nil; state = .locked
        isSaving = false; decisionFailed = false
    }

    func stop() {
        observation?.cancel(); observation = nil
        invalidate()
    }

    func dismissError() { decisionFailed = false }

    func validatedSourceID(expected: GraphReviewIdentity) -> String? {
        (try? current(expected))?.source.sourceID
    }

    private func validate(_ value: GraphReviewSnapshot) throws {
        guard !value.identity.scope.accountID.isEmpty,
              !value.identity.sourceDigest.isEmpty,
              !value.identity.candidateRevision.isEmpty,
              !value.identity.permissionRevision.isEmpty,
              value.sourceTitle.count <= 512, value.acceptedEntities.count <= 1_000,
              value.citingFacts.count <= 1_000,
              Set(value.citingFacts.map(\.id)).count == value.citingFacts.count,
              value.citingFacts.allSatisfy({ !$0.id.isEmpty && !$0.id.contains("/") && $0.id.utf8.count <= 512 && !$0.statement.isEmpty && $0.statement.utf8.count <= 4_000 }),
              value.acceptedEntities.allSatisfy({ !$0.name.isEmpty && $0.name.count <= 256 &&
                  !$0.kind.isEmpty && $0.kind.count <= 64 && ($0.context?.count ?? 0) <= 512 }),
              value.identity.sourceID == value.source.sourceID,
              value.identity.sourceRevision == value.source.revision,
              value.identity.sourceDigest == value.source.sourceDigest,
              value.identity.sourceGeneration == value.source.sourceGeneration,
              Set(value.acceptedEntities.map(\.id)).count == value.acceptedEntities.count else {
            throw GraphReviewError.invalidSnapshot
        }
        try GraphCandidateValidator.validate(value.record, against: value.source)
        if let dated = value.datedSource {
            guard dated.sourceID == value.identity.sourceID, dated.digest == value.identity.sourceDigest,
                  dated.generation == value.source.sourceGeneration, dated.passages.map(\.text) == value.source.userPassages else { throw GraphReviewError.invalidSnapshot }
        }
    }

    private func current(_ expected: GraphReviewIdentity) throws -> GraphReviewSnapshot {
        guard state == .ready, let value = snapshot, value.identity == expected else {
            throw GraphReviewError.staleSelection
        }
        try provider.validate(expected)
        return value
    }

    func acceptMention(expected: GraphReviewIdentity, mentionID: String,
                       choice: GraphReviewEntityChoice) async {
        guard !isSaving else { return }
        let request = generation
        do {
            let value = try current(expected)
            guard let mention = value.record.mentions.first(where: { $0.id == mentionID }) else {
                throw GraphReviewError.staleSelection
            }
            if case .existing(let id) = choice {
                guard GraphReviewDisambiguation.selectable(value.acceptedEntities, kind: mention.kind.rawValue)
                    .contains(where: { $0.id == id }) else {
                    throw GraphReviewError.staleSelection
                }
            }
            isSaving = true; decisionFailed = false
            try await provider.acceptMention(expected: expected, mentionID: mentionID, choice: choice)
            guard !Task.isCancelled, generation == request else { return }
            isSaving = false
            await reload()
        } catch {
            guard generation == request, state != .locked else { return }
            isSaving = false; decisionFailed = true
        }
    }

    func acceptRelationship(expected: GraphReviewIdentity, index: Int,
                            subjectID: UUID, objectID: UUID, assertionID: String,
                            recordedPassage: GraphReviewRecordedPassage? = nil) async {
        guard !isSaving else { return }
        let request = generation
        do {
            let value = try current(expected)
            guard value.record.relationships.indices.contains(index), subjectID != objectID else {
                throw GraphReviewError.staleSelection
            }
            guard value.citingFacts.contains(where: { $0.id == assertionID }) else { throw GraphReviewError.staleSelection }
            let relationship = value.record.relationships[index]
            if let recordedPassage {
                guard recordedPassage == GraphReviewRecordedPassage.unique(in: value.datedSource, excerpt: relationship.excerpt) else {
                    throw GraphReviewError.staleSelection
                }
            }
            guard let subject = value.record.mentions.first(where: { $0.id == relationship.subjectID }),
                  let object = value.record.mentions.first(where: { $0.id == relationship.objectID }),
                  GraphReviewDisambiguation.selectable(value.acceptedEntities, kind: subject.kind.rawValue)
                    .contains(where: { $0.id == subjectID }),
                  GraphReviewDisambiguation.selectable(value.acceptedEntities, kind: object.kind.rawValue)
                    .contains(where: { $0.id == objectID }) else {
                throw GraphReviewError.staleSelection
            }
            isSaving = true; decisionFailed = false
            try await provider.acceptRelationship(expected: expected, relationshipIndex: index,
                                                  subjectID: subjectID, objectID: objectID, assertionID: assertionID, recordedPassage: recordedPassage)
            guard !Task.isCancelled, generation == request else { return }
            isSaving = false
            await reload()
        } catch {
            guard generation == request, state != .locked else { return }
            isSaving = false; decisionFailed = true
        }
    }
}

private enum GraphReviewSelection: Identifiable {
    case mention(String)
    case relationship(Int)

    var id: String {
        switch self {
        case .mention(let id): return "mention-\(id)"
        case .relationship(let index): return "relationship-\(index)"
        }
    }
}

/// This screen is only presented after a fully implemented provider has been
/// installed. It does not create, merge or accept anything on appearance.
struct GraphSuggestionReviewView: View {
    @StateObject private var model: GraphSuggestionReviewModel
    private let onOpenSource: ((String) -> Void)?
    @State private var selection: GraphReviewSelection?
    @State private var subjectID: UUID?
    @State private var objectID: UUID?
    @State private var existingID: UUID?
    @State private var useRecordedDate = false
    @State private var assertionID: String?

    init(provider: any GraphSuggestionReviewProvider, onOpenSource: ((String) -> Void)? = nil) {
        _model = StateObject(wrappedValue: GraphSuggestionReviewModel(provider: provider))
        self.onOpenSource = onOpenSource
    }

    var body: some View {
        ThemedScroll {
            VStack(alignment: .leading, spacing: Spacing.m) {
                switch model.state {
                case .loading:
                    ProgressView("Loading suggestions").frame(maxWidth: .infinity, minHeight: 200)
                case .locked:
                    status("Suggestions locked", "Unlock your journal to review suggestions.")
                case .failed:
                    status("Couldn't load suggestions", "Check the source and try again.")
                case .ready:
                    if let snapshot = model.snapshot { suggestions(snapshot) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Review suggestions")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.reload() }
        .onChange(of: model.state) { _, state in
            if state != .ready { selection = nil; subjectID = nil; objectID = nil; existingID = nil; useRecordedDate = false; assertionID = nil }
        }
        .onDisappear { selection = nil; model.stop() }
        .sheet(item: $selection) { item in
            if let snapshot = model.snapshot {
                NavigationStack { review(item, snapshot: snapshot) }
            }
        }
        .alert("Couldn't confirm the decision", isPresented: Binding(
            get: { model.decisionFailed }, set: { if !$0 { model.dismissError() } }
        )) {
            Button("OK", role: .cancel) { model.dismissError() }
        } message: {
            Text("The source or account may have changed, or the network may be unavailable. Refresh before trying again.")
        }
    }

    private func suggestions(_ snapshot: GraphReviewSnapshot) -> some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("Argo suggested these connections from your words. Review each one before adding it.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
            Text(snapshot.sourceTitle).font(.headline).foregroundStyle(Color.textPrimary)
            if let onOpenSource {
                Button("Open source") {
                    guard let sourceID = model.validatedSourceID(expected: snapshot.identity) else { return }
                    onOpenSource(sourceID)
                }.frame(minHeight: 44)
            }
            if snapshot.record.mentions.isEmpty && snapshot.record.relationships.isEmpty {
                Text("No suggestions to review.").foregroundStyle(Color.textSecondary)
            }
            if !snapshot.record.mentions.isEmpty {
                ThemedSection(header: "People, places and topics") {
                    ForEach(snapshot.record.mentions, id: \.id) { mention in
                        Button {
                            existingID = nil
                            selection = .mention(mention.id)
                        } label: {
                            ThemedRow {
                                HStack {
                                    VStack(alignment: .leading, spacing: Spacing.xs) {
                                        Text(mention.surface).foregroundStyle(Color.textPrimary)
                                        Text(mention.kind.rawValue.capitalized).font(.captionText).foregroundStyle(Color.textSecondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(Color.textSecondary)
                                }
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
            if !snapshot.record.relationships.isEmpty {
                ThemedSection(header: "Relationships") {
                    ForEach(Array(snapshot.record.relationships.enumerated()), id: \.offset) { index, relation in
                        Button {
                            subjectID = nil; objectID = nil; useRecordedDate = false; assertionID = nil
                            selection = .relationship(index)
                        } label: {
                            ThemedRow {
                                HStack {
                                    Text(relationshipLabel(relation, snapshot: snapshot)).foregroundStyle(Color.textPrimary)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(Color.textSecondary)
                                }
                            }
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func review(_ item: GraphReviewSelection, snapshot: GraphReviewSnapshot) -> some View {
        ThemedScroll {
            VStack(alignment: .leading, spacing: Spacing.m) {
                switch item {
                case .mention(let id):
                    if let mention = snapshot.record.mentions.first(where: { $0.id == id }) {
                        mentionReview(mention, snapshot: snapshot)
                    }
                case .relationship(let index):
                    if snapshot.record.relationships.indices.contains(index) {
                        relationshipReview(snapshot.record.relationships[index], index: index, snapshot: snapshot)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Review suggestion")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { selection = nil } } }
    }

    private func mentionReview(_ mention: GraphCandidateRecord.Mention, snapshot: GraphReviewSnapshot) -> some View {
        let candidates = GraphReviewDisambiguation.selectable(snapshot.acceptedEntities, kind: mention.kind.rawValue)
        let allCandidates = snapshot.acceptedEntities.filter { $0.kind == mention.kind.rawValue }
        return VStack(alignment: .leading, spacing: Spacing.m) {
            Text(mention.surface).font(.entryTitle).foregroundStyle(Color.textPrimary)
            Text(mention.kind.rawValue.capitalized).font(.captionText).foregroundStyle(Color.textSecondary)
            evidence(mention.excerpt, sourceTitle: snapshot.sourceTitle)
            Button("Create a separate \(mention.kind.rawValue)") {
                Task { await model.acceptMention(expected: snapshot.identity, mentionID: mention.id, choice: .createNew) }
            }
            .disabled(model.isSaving)
            .frame(minHeight: 44)
            if !candidates.isEmpty {
                Text("Or choose an existing identity").font(.headline).foregroundStyle(Color.textPrimary)
                Picker("Existing identity", selection: $existingID) {
                    Text("Choose an identity").tag(Optional<UUID>.none)
                    ForEach(candidates) { entity in
                        Text(entityLabel(entity)).tag(Optional(entity.id))
                    }
                }
                Button("Use selected identity") {
                    guard let existingID else { return }
                    Task { await model.acceptMention(expected: snapshot.identity, mentionID: mention.id, choice: .existing(existingID)) }
                }
                .disabled(existingID == nil || model.isSaving)
                .frame(minHeight: 44)
            }
            if candidates.count < allCandidates.count {
                Text("Some same-name identities need distinct details before they can be selected.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            if model.isSaving { ProgressView("Saving decision") }
        }
    }

    private func relationshipReview(_ relation: GraphCandidateRecord.Relationship, index: Int,
                                    snapshot: GraphReviewSnapshot) -> some View {
        let subject = snapshot.record.mentions.first { $0.id == relation.subjectID }
        let object = snapshot.record.mentions.first { $0.id == relation.objectID }
        let subjects = GraphReviewDisambiguation.selectable(snapshot.acceptedEntities, kind: subject?.kind.rawValue ?? "")
        let objects = GraphReviewDisambiguation.selectable(snapshot.acceptedEntities, kind: object?.kind.rawValue ?? "")
        let allSubjects = snapshot.acceptedEntities.filter { $0.kind == subject?.kind.rawValue }
        let allObjects = snapshot.acceptedEntities.filter { $0.kind == object?.kind.rawValue }
        let recordedPassage = GraphReviewRecordedPassage.unique(in: snapshot.datedSource, excerpt: relation.excerpt)
        return VStack(alignment: .leading, spacing: Spacing.m) {
            Text(relationshipLabel(relation, snapshot: snapshot)).font(.headline).foregroundStyle(Color.textPrimary)
            evidence(relation.excerpt, sourceTitle: snapshot.sourceTitle)
            if let recordedPassage {
                Toggle("Use the source's recorded date", isOn: $useRecordedDate)
                Text(recordedPassage.recordedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            Text("Choose the accepted identities this relationship refers to.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
            if subjects.count < allSubjects.count || objects.count < allObjects.count {
                Text("Some same-name identities need distinct details before they can be selected.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
            }
            Picker(subject?.surface ?? "First identity", selection: $subjectID) {
                Text("Choose first identity").tag(Optional<UUID>.none)
                ForEach(subjects) { entity in Text(entityLabel(entity)).tag(Optional(entity.id)) }
            }
            Picker(object?.surface ?? "Second identity", selection: $objectID) {
                Text("Choose second identity").tag(Optional<UUID>.none)
                ForEach(objects) { entity in Text(entityLabel(entity)).tag(Optional(entity.id)) }
            }
            Text("Choose a memory that cites this source. Confirm it supports the relationship.")
                .font(.captionText).foregroundStyle(Color.textSecondary)
            Picker("Supporting memory", selection: $assertionID) {
                Text("Choose a memory").tag(Optional<String>.none)
                ForEach(snapshot.citingFacts) { fact in Text(fact.statement).tag(Optional(fact.id)) }
            }
            Button("Accept relationship") {
                guard let subjectID, let objectID, let assertionID, subjectID != objectID else { return }
                Task { await model.acceptRelationship(expected: snapshot.identity, index: index,
                                                      subjectID: subjectID, objectID: objectID,
                                                      assertionID: assertionID,
                                                      recordedPassage: useRecordedDate ? recordedPassage : nil) }
            }
            .disabled(subjectID == nil || objectID == nil || assertionID == nil || subjectID == objectID || model.isSaving)
            .frame(minHeight: 44)
            if model.isSaving { ProgressView("Saving decision") }
        }
    }

    private func evidence(_ excerpt: String, sourceTitle: String) -> some View {
        ThemedSection(header: "Source: \(sourceTitle)") {
            ThemedRow { Text(excerpt).foregroundStyle(Color.textPrimary).textSelection(.enabled) }
        }
    }

    private func entityLabel(_ entity: GraphReviewAcceptedEntity) -> String {
        if let context = entity.context, !context.isEmpty { return "\(entity.name) - \(context)" }
        return entity.name
    }

    private func relationshipLabel(_ relation: GraphCandidateRecord.Relationship,
                                   snapshot: GraphReviewSnapshot) -> String {
        let subject = snapshot.record.mentions.first { $0.id == relation.subjectID }?.surface ?? ""
        let object = snapshot.record.mentions.first { $0.id == relation.objectID }?.surface ?? ""
        return "\(subject) \(relation.predicate) \(object)"
    }

    private func status(_ title: String, _ message: String) -> some View {
        VStack(spacing: Spacing.m) {
            Text(title).font(.headline).foregroundStyle(Color.textPrimary)
            Text(message).foregroundStyle(Color.textSecondary)
            Button("Retry") { Task { await model.reload() } }.frame(minHeight: 44)
        }.frame(maxWidth: .infinity, minHeight: 200)
    }
}
