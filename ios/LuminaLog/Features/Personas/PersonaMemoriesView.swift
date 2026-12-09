import SwiftUI

/// The persona's memories remain private to the current account.
struct PersonaMemoriesView: View {
    let personaID: String
    let personaName: String
    @EnvironmentObject private var services: AppServices
    @State private var memories: [PersonaMemory] = []
    @State private var error: String?
    @State private var editing: PersonaMemory?
    @State private var draft = ""
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Text("Memories are created after conversations when Past conversations is enabled. A deleted memory keeps an encrypted record so it does not return.")
                    .font(.captionText).foregroundStyle(Color.textSecondary)
                if !loaded { ProgressView() }
                else if memories.isEmpty { Text("No memories yet.").foregroundStyle(Color.textSecondary) }
                ForEach(memories) { memory in
                    HStack {
                        Text(memory.statement).font(.uiBody)
                        Spacer()
                        Menu {
                            Button("Edit") { draft = memory.statement; editing = memory }
                            Button("Delete", role: .destructive) { Task { await delete(memory) } }
                        } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
                    }
                    .padding(Spacing.m)
                    .background(RoundedRectangle(cornerRadius: CornerRadius.large).fill(Color.cardBackground))
                }
                if let error { Text(error).foregroundStyle(Color.textSecondary).font(.captionText) }
            }.padding(Spacing.screenMargin).padding(.bottom, AppTabBar.scrollBottomPadding)
        }
        .background(Color.appBackground.ignoresSafeArea())
        .navigationTitle("Memories")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            for await _ in services.auth.authStateStream() {
                memories = []
                loaded = false
                editing = nil
                await reload()
            }
        }
        .alert("Edit memory", isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            TextField("Memory", text: $draft)
            Button("Save") { if let memory = editing { Task { await save(memory) } } }
            Button("Cancel", role: .cancel) { editing = nil }
        }
    }

    private func reload() async {
        guard let uid = services.auth.currentUserId, let service = services.personaMemoryService else { error = "Unlock your journal to see memories."; loaded = true; return }
        do { memories = try await service.memories(accountID: uid, personaID: personaID); error = nil }
        catch { self.error = "Could not load memories. Check your connection and try again." }
        loaded = true
    }
    private func delete(_ memory: PersonaMemory) async {
        guard let uid = services.auth.currentUserId, let service = services.personaMemoryService else { return }
        do { try await service.delete(memory: memory, accountID: uid, personaID: personaID); await reload() }
        catch { self.error = "Could not delete this memory." }
    }
    private func save(_ original: PersonaMemory) async {
        guard let uid = services.auth.currentUserId, let service = services.personaMemoryService else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 500 else { error = "Enter a memory of up to 500 characters."; return }
        var changed = original; changed.statement = text
        do { try await service.save(memory: changed, accountID: uid, personaID: personaID); await reload() }
        catch { self.error = "Could not save this memory." }
    }
}
