import SwiftUI

/// Swipeable profile photos for a persona. Falls back to the initial avatar while an image loads.
struct PersonaGalleryView: View {
    let persona: Persona
    @State private var page = 0

    var body: some View {
        TabView(selection: $page) {
            ForEach(Array(persona.gallery.enumerated()), id: \.offset) { index, urlString in
                ZStack {
                    Rectangle().fill(PersonaAvatarView.color(for: persona.category).opacity(0.25))
                    if let url = URL(string: urlString) {
                        AsyncImage(url: url) { phase in
                            if let image = phase.image {
                                image.resizable().scaledToFill()
                            } else if phase.error != nil {
                                Image(systemName: "photo").foregroundStyle(Color.textSecondary)
                            } else {
                                ProgressView()
                            }
                        }
                    }
                }
                .clipped()
                .tag(index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .always))
        .frame(height: 380)
        .clipShape(RoundedRectangle(cornerRadius: CornerRadius.large, style: .continuous))
        .accessibilityLabel("\(persona.name) photos, \(persona.gallery.count)")
    }
}
