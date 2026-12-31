import SwiftUI

/// Legacy batches and rejected drafts use the theme library.
/// Private Mirror text is never used as a fallback.
enum MirrorEdition: String, CaseIterable {
    case practice, pause, connection, `return`

    var captions: [String] {
        switch self {
        case .practice:
            ["A little practice changes what feels possible.",
             "Leave the tools where you can see them tomorrow.",
             "Getting stuck can show you exactly what to try next.",
             "The first try left a rough edge. The next one made it a little smoother."]
        case .pause:
            ["Sometimes the clearest thought arrives in a quiet minute.",
             "There’s room for a breath between the question and the answer.",
             "A slower pace leaves more of the view in focus.",
             "The path bent out of sight. After a short rest, the next few steps came into view."]
        case .connection:
            ["A small invitation can make it easier to speak.",
             "A simple “How are you?” is enough to begin.",
             "Listening gives two people a place to start.",
             "One person left a little space in the conversation. Someone else found the words to fill it."]
        case .return:
            ["Coming back is a skill of its own.",
             "You can pick up where you left off.",
             "A gap in the rhythm still leaves a beat to come back to.",
             "The bookmark sat there for a while. Then the book opened, right where the story had paused."]
        }
    }

    static let headings = ["Insight", "Reminder", "Perspective", "A small story"]

    func selected(_ themes: [String]?, drafts: [String]? = nil) -> [String] {
        if let drafts, drafts.count == 4, Set(drafts).count == 4,
           drafts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.count <= 125 }) {
            return drafts
        }
        guard let themes, themes.count == 4 else { return captions }
        return themes.enumerated().map { index, theme in
            (MirrorEdition(rawValue: theme) ?? self).captions[index]
        }
    }

    @MainActor func images(background: UIImage?, credit: String?, themes: [String]? = nil, drafts: [String]? = nil) -> [UIImage] {
        selected(themes, drafts: drafts).enumerated().compactMap { index, caption in
            let card = ZStack(alignment: .leading) {
                Color(red: 0.09, green: 0.17, blue: 0.19)
                if let background {
                    Image(uiImage: background).resizable().scaledToFill()
                        .frame(width: 540, height: 675).clipped()
                }
                LinearGradient(colors: [.black.opacity(0.42), .black.opacity(0.2), .black.opacity(0.92)],
                               startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 22) {
                    HStack {
                        Text("ARGO   /   DAILY MIRROR").tracking(2)
                        Spacer()
                        Text("0\(index + 1)   /   04")
                    }.font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text(Self.headings[index].uppercased()).tracking(3)
                        .font(.system(size: 16, weight: .bold)).foregroundStyle(Color(red: 1, green: 0.85, blue: 0.61))
                    Text(caption).font(.system(size: 40, weight: .medium, design: .serif))
                        .lineSpacing(4).minimumScaleFactor(0.6).lineLimit(10)
                    Divider().overlay(.white.opacity(0.5))
                    Text(credit ?? "Argo Private AI Journal").font(.system(size: 14)).lineLimit(1)
                }.padding(40).foregroundStyle(.white)
            }.frame(width: 540, height: 675).clipped()
            let renderer = ImageRenderer(content: card)
            renderer.scale = 2
            return renderer.uiImage
        }
    }
}

struct MirrorCarouselView: View {
    let carousel: MirrorCarousel
    @State private var preview = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Your story · Private", systemImage: "lock.fill").font(.caption)
            Text(carousel.story).font(.system(.title3, design: .serif)).fixedSize(horizontal: false, vertical: true)
            if let edition = MirrorEdition(rawValue: carousel.theme) {
                Button { preview = true } label: {
                    Label("Preview 4 share cards", systemImage: "rectangle.stack")
                }.buttonStyle(.borderedProminent)
                    .sheet(isPresented: $preview) { MirrorPreview(edition: edition, photo: carousel.photo, themes: carousel.cardThemes, drafts: carousel.shareCaptions) }
            }
        }.padding().frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentWarm.opacity(0.09), in: RoundedRectangle(cornerRadius: 20))
    }
}

private struct MirrorPreview: View {
    let edition: MirrorEdition
    let photo: MirrorCarousel.Photo?
    let themes: [String]?
    let drafts: [String]?
    @State private var reviewed = false
    @Environment(\.dismiss) private var dismiss
    @State private var images: [UIImage] = []
    @State private var sharing = false
    @State private var failed = false
    @State private var usedPhoto = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if failed {
                    Text("Couldn’t prepare all four cards. Close and try again.")
                } else if images.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TabView {
                        ForEach(images.indices, id: \.self) { index in
                            Image(uiImage: images[index]).resizable().scaledToFit()
                                .accessibilityLabel(edition.selected(themes, drafts: drafts)[index]).padding(.bottom, 36)
                        }
                    }.tabViewStyle(.page).indexViewStyle(.page(backgroundDisplayMode: .always))
                    if usedPhoto, let photo, let link = URL(string: photo.photographerUrl),
                       link.scheme == "https", link.host == "unsplash.com" {
                        Link("Photo by \(photo.photographerName) on Unsplash", destination: link).font(.caption)
                    }
                    Toggle("I checked all four cards for private details", isOn: $reviewed)
                        .font(.footnote).multilineTextAlignment(.center)
                    Button("Share 4 images") { sharing = true }.buttonStyle(.borderedProminent)
                        .disabled(!reviewed)
                        .sheet(isPresented: $sharing) { ActivityView(items: images) }
                }
            }.padding().navigationTitle("Share preview").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Close") { dismiss() } }
        }.task {
            guard images.isEmpty else { return }
            var background: UIImage?
            if let url = photo?.url,
               let (data, response) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 10)),
               response.url?.host == "images.unsplash.com", !Task.isCancelled {
                background = UIImage(data: data)
            }
            guard !Task.isCancelled else { return }
            usedPhoto = background != nil
            let credit = usedPhoto ? photo.map { "Photo by \($0.photographerName) on Unsplash" } : nil
            images = edition.images(background: background, credit: credit, themes: themes, drafts: drafts)
            failed = images.count != 4
        }
    }
}
