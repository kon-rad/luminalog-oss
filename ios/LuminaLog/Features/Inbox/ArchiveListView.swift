import SwiftUI

/// Placeholder for the archive list. Full implementation depends on
/// Task 9 (InfoArchiveEntry + InfoArchiveRepository).
/// Revisit when those types are available.
struct ArchiveListView: View {

    let entries: [Any]
    var onDelete: ((String) async -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: Spacing.m) {
                Image(systemName: "archivebox")
                    .font(.system(size: 48))
                    .foregroundStyle(Color.textSecondary)
                Text("Archive is empty")
                    .font(.title3)
                    .foregroundStyle(Color.textPrimary)
                Text("Responses you send will appear here.")
                    .font(.body)
                    .foregroundStyle(Color.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.appBackground)
            #if os(iOS)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            #endif
            .navigationTitle("Archive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }.foregroundStyle(Color.accentText)
                }
            }
        }
        .presentationBackground(Color.appBackground)
        .presentationCornerRadius(CornerRadius.xLarge)
    }
}
