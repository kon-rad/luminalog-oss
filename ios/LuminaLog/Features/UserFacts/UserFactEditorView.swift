import SwiftUI

/// What the editor collects. `validFrom` is nil unless the user sets a start date.
struct UserFactDraft: Equatable {
    var category: UserFactCategory = .person
    var memoryKind: UserFactMemoryKind = .semantic
    var importance: Int = 8
    var subject = ""
    var statement = ""
    var hasSince = false
    var since = Date()

    static let statementLimit = 200

    var validFrom: Date? { hasSince ? since : nil }

    var isValid: Bool {
        let trimmed = statement.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.count <= Self.statementLimit
    }

    init() {}

    init(fact: UserFact) {
        category = fact.category
        memoryKind = fact.memoryKind
        importance = fact.importance
        subject = fact.subject
        statement = fact.statement
        hasSince = fact.validFrom != nil
        since = fact.validFrom ?? Date()
    }
}

/// Add or edit a fact. Saving makes it the user's own: extraction never rewrites it.
struct UserFactEditorView: View {

    let title: String
    let onSave: (UserFactDraft) -> Void
    @State private var draft: UserFactDraft
    @Environment(\.dismiss) private var dismiss

    init(title: String, draft: UserFactDraft = UserFactDraft(), onSave: @escaping (UserFactDraft) -> Void) {
        self.title = title
        self.onSave = onSave
        _draft = State(initialValue: draft)
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection {
                    ThemedRow {
                        Picker("Category", selection: $draft.category) {
                            ForEach(UserFactCategory.allCases, id: \.self) { category in
                                Label(category.singular, systemImage: category.systemImage).tag(category)
                            }
                        }
                        .tint(Color.accentText)
                    }
                    ThemedDivider()
                    ThemedRow {
                        Picker("Type", selection: $draft.memoryKind) {
                            ForEach(UserFactMemoryKind.allCases, id: \.self) { kind in
                                Text(kind.label).tag(kind)
                            }
                        }
                        .tint(Color.accentText)
                    }
                    ThemedDivider()
                    ThemedRow {
                        Stepper("Importance: \(draft.importance) / 10", value: $draft.importance, in: 1...10)
                    }
                }
                ThemedSection(footer: "Written the way you'd say it, for example \"Maya is my younger sister.\"") {
                    ThemedRow {
                        TextField("Who or what (optional)", text: $draft.subject)
                    }
                    ThemedDivider()
                    ThemedRow {
                        TextField("What's true", text: $draft.statement, axis: .vertical)
                            .lineLimit(2...5)
                    }
                }
                ThemedSection {
                    ThemedRow {
                        Toggle("I know when it started", isOn: $draft.hasSince)
                            .tint(Color.accentWarm)
                    }
                    if draft.hasSince {
                        ThemedDivider()
                        ThemedRow {
                            DatePicker("True since", selection: $draft.since, in: ...Date(), displayedComponents: .date)
                        }
                    }
                }
            }
            .formThemed()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(Color.accentText)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(draft)
                        dismiss()
                    }
                    .foregroundStyle(Color.accentText)
                    .disabled(!draft.isValid)
                }
            }
        }
    }
}

/// "Not true anymore": when it stopped. Never earlier than when it started.
struct NotTrueAnymoreSheet: View {

    let fact: UserFact
    let onSave: (Date) -> Void
    @State private var endedOn: Date
    @Environment(\.dismiss) private var dismiss
    /// Captured once, so the range and the initial date agree.
    private let now: Date

    init(fact: UserFact, now: Date = Date(), onSave: @escaping (Date) -> Void) {
        self.fact = fact
        self.onSave = onSave
        self.now = now
        _endedOn = State(initialValue: Self.initialEnd(validFrom: fact.validFrom, now: now))
    }

    /// The picker's range. A start later than now (stored by a device with a fast
    /// clock) is clamped to now: a range whose lower bound exceeds the upper traps.
    static func range(validFrom: Date?, now: Date) -> ClosedRange<Date> {
        min(validFrom ?? .distantPast, now)...now
    }

    /// Today, clamped into `range`.
    static func initialEnd(validFrom: Date?, now: Date) -> Date {
        let bounds = range(validFrom: validFrom, now: now)
        return min(max(now, bounds.lowerBound), bounds.upperBound)
    }

    var body: some View {
        NavigationStack {
            ThemedScroll {
                ThemedSection(footer: "Argo keeps it in your history, with when it was true.") {
                    ThemedRow {
                        Text(fact.statement).font(.journalBody).foregroundStyle(Color.textPrimary)
                    }
                }
                ThemedSection {
                    ThemedRow {
                        DatePicker("Stopped being true on", selection: $endedOn,
                                   in: Self.range(validFrom: fact.validFrom, now: now), displayedComponents: .date)
                    }
                }
            }
            .formThemed()
            .navigationTitle("Not true anymore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.foregroundStyle(Color.accentText) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave(endedOn)
                        dismiss()
                    }
                    .foregroundStyle(Color.accentText)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

private extension View {
    /// Theme-driven sheet chrome: app background, tint, toolbar and presentation tokens.
    func formThemed() -> some View {
        self
            .tint(Color.accentWarm)
            .foregroundStyle(Color.textPrimary)
            #if os(iOS)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            #endif
            .presentationBackground(Color.appBackground)
            .presentationCornerRadius(CornerRadius.xLarge)
    }
}
