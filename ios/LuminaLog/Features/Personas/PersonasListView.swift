import SwiftUI

/// The persona catalogue: category chips, search, rows with a star, and a detail screen.
struct PersonasListView: View {

    @StateObject private var viewModel: PersonasViewModel
    private let onChat: (PersonaContext) -> Void
    private let onCall: (PersonaContext) -> Void

    init(
        service: PersonaService,
        initialChip: String = PersonasViewModel.allChip,
        onChat: @escaping (PersonaContext) -> Void,
        onCall: @escaping (PersonaContext) -> Void
    ) {
        _viewModel = StateObject(wrappedValue: PersonasViewModel(service: service, initialChip: initialChip))
        self.onChat = onChat
        self.onCall = onCall
    }

    var body: some View {
        VStack(spacing: 0) {
                searchField
                chipRow
                content
            }
            .background(Color.appBackground.ignoresSafeArea())
            .navigationTitle("Personas")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ForEach(PersonasViewModel.Sort.allCases, id: \.self) { option in
                            Button { viewModel.sort = option } label: {
                                if viewModel.sort == option { Label(option.rawValue, systemImage: "checkmark") }
                                else { Text(option.rawValue) }
                            }
                        }
                    } label: { Image(systemName: "arrow.up.arrow.down").frame(width: 44, height: 44) }
                    .accessibilityLabel("Sort personas")
                }
            }
            .navigationDestination(for: String.self) { id in
                if let persona = viewModel.persona(id: id) {
                    PersonaDetailView(persona: persona, listViewModel: viewModel, onChat: onChat, onCall: onCall)
                }
            }
            .task { await viewModel.load() }
            .alert("Favorite not saved", isPresented: Binding(
                get: { viewModel.favoriteError != nil },
                set: { if !$0 { viewModel.dismissFavoriteError() } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(viewModel.favoriteError ?? "")
            }
    }

    private var searchField: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.textTertiary)
            TextField("Search personas", text: $viewModel.searchText)
                .font(.uiBody)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !viewModel.searchText.isEmpty {
                Button { viewModel.searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.textTertiary)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Spacing.m)
        .frame(minHeight: 44)
        .background(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).fill(Color.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.medium, style: .continuous).stroke(Color.line, lineWidth: 1))
        .padding(.horizontal, Spacing.screenMargin)
        .padding(.top, Spacing.s)
    }

    private var chipRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHGrid(rows: [GridItem(.fixed(44), spacing: Spacing.xs), GridItem(.fixed(44))], spacing: Spacing.xs) {
                ForEach(viewModel.chips, id: \.self) { chip in
                    let selected = chip == viewModel.selectedChip
                    Button { viewModel.selectedChip = chip } label: {
                        HStack(spacing: 4) {
                            if chip == PersonasViewModel.favoritesChip {
                                Image(systemName: "star.fill").font(.captionText)
                            }
                            Text(PersonaConfig.shortCategory(chip)).font(.captionText.weight(.medium))
                        }
                        .foregroundStyle(selected ? Color.onAccent : Color.textPrimary)
                        .padding(.horizontal, Spacing.s)
                        .frame(minHeight: 44)
                        .background(Capsule().fill(selected ? Color.accentWarm : Color.accentTint).padding(.vertical, 4))
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, Spacing.screenMargin)
            .padding(.vertical, Spacing.s)
        }
        .frame(height: 88 + Spacing.xs + 2 * Spacing.s)
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoading && viewModel.personas.isEmpty {
            Spacer()
            ProgressView("Loading personas")
                .tint(Color.accentWarm)
            Spacer()
        } else if let error = viewModel.errorMessage, viewModel.personas.isEmpty {
            Spacer()
            EmptyStateView(
                systemImage: "wifi.exclamationmark", title: "Personas unavailable", message: error,
                actionTitle: "Try again", action: { Task { await viewModel.load() } }
            )
            .padding(.horizontal, Spacing.screenMargin)
            Spacer()
        } else if viewModel.filtered.isEmpty {
            Spacer()
            emptyState
                .padding(.horizontal, Spacing.screenMargin)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: Spacing.s) {
                    ForEach(viewModel.filtered) { persona in
                        row(persona)
                    }
                }
                .padding(.horizontal, Spacing.screenMargin)
                .padding(.bottom, AppTabBar.scrollBottomPadding)
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !viewModel.searchText.isEmpty {
            EmptyStateView(systemImage: "magnifyingglass", title: "No matches", message: "No personas match \"\(viewModel.searchText)\" in this list.")
        } else if viewModel.selectedChip == PersonasViewModel.favoritesChip {
            EmptyStateView(systemImage: "star", title: "No favorites yet", message: "Tap the star on a persona to keep it here.")
        } else {
            EmptyStateView(systemImage: "person.2", title: "Nobody here yet", message: "This category has no personas right now.")
        }
    }

    private func row(_ persona: Persona) -> some View {
        HStack(spacing: Spacing.s) {
            NavigationLink(value: persona.id) {
                HStack(spacing: Spacing.m) {
                    PersonaAvatarView(persona: persona)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(persona.name)
                            .font(.entryTitle)
                            .foregroundStyle(Color.textPrimary)
                        HStack(spacing: Spacing.s) {
                            if let rating = persona.averageRating {
                                Label(String(format: "%.1f", rating), systemImage: "star.fill")
                            }
                            Label(persona.chatCount.map { String($0) } ?? "–", systemImage: "bubble.left")
                        }
                        .font(.captionText).foregroundStyle(Color.accentText)
                        Text(persona.tagline)
                            .font(.captionText)
                            .foregroundStyle(Color.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            PersonaStarButton(isFavorite: persona.isFavorite) {
                Task { await viewModel.toggleFavorite(persona) }
            }
        }
        .padding(.horizontal, Spacing.cardPaddingH)
        .padding(.vertical, Spacing.cardPaddingV)
        .background(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).fill(Color.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous).stroke(Color.line, lineWidth: 1))
    }
}

struct PersonaStarButton: View {
    let isFavorite: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.system(size: 20))
                .foregroundStyle(isFavorite ? Color.accentWarm : Color.textTertiary)
                .frame(width: 44, height: 44)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isFavorite ? "Remove from favorites" : "Add to favorites")
    }
}

#Preview("Personas") {
    PersonasListView(service: MockPersonaService(), onChat: { _ in }, onCall: { _ in })
}

#Preview("Personas - empty favorites") {
    PersonasListView(service: MockPersonaService(personas: []), initialChip: PersonasViewModel.favoritesChip, onChat: { _ in }, onCall: { _ in })
}
