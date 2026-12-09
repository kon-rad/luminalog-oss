import SwiftUI

/// Round persona avatar for chat bubbles, list rows and the call screen. Works from the
/// fields stored on a persona chat, so it needs no catalogue lookup. Falls back to the
/// persona's initial when the image is missing or still loading.
struct ChatPersonaAvatar: View {
    let name: String
    let avatarURL: String?
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            Circle().fill(Color.accentWarm)
            Text(String(name.prefix(1)).uppercased())
                .font(.system(size: size * 0.42, weight: .semibold, design: .serif))
                .foregroundStyle(Color.onAccent)
            if let avatarURL, let url = URL(string: avatarURL) {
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
