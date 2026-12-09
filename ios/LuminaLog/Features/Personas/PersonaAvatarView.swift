import SwiftUI

/// Round avatar: the remote image, or the persona's initial on a category colour.
struct PersonaAvatarView: View {
    let persona: Persona
    var size: CGFloat = 52

    static func color(for category: String) -> Color {
        let palette: [Color] = [.tintText, .tintVoice, .tintVideo, .tintImage, .accentWarm, .goldSurface, .plate]
        let index = PersonaConfig.categories.firstIndex(of: category) ?? 0
        return palette[index % palette.count]
    }

    var body: some View {
        ZStack {
            Circle().fill(Self.color(for: persona.category))
            Text(String(persona.name.prefix(1)).uppercased())
                .font(.system(size: size * 0.42, weight: .semibold, design: .serif))
                .foregroundStyle(Color.onAccent)
            if let urlString = persona.avatarImageURL, let url = URL(string: urlString) {
                AsyncImage(url: url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.line, lineWidth: 1))
        .accessibilityHidden(true)
    }
}
