import SwiftUI

/// Which page the gallery opens on. Identifiable so the cover is presented
/// with `fullScreenCover(item:)`, which always builds its content from the
/// value that triggered it.
struct JournalImageGalleryStart: Identifiable, Equatable {
    let index: Int
    var id: Int { index }
}

/// Full-screen viewer for the pages of one journal entry: the selected page
/// large, a row of thumbnails underneath, swipe sideways to move between
/// pages, pinch to zoom, and the X button or a downward drag to close.
struct JournalImageGallery: View {

    let items: [MediaItem]
    let media: MediaUploader

    @Environment(\.dismiss) private var dismiss
    @State private var selection: Int

    init(items: [MediaItem], media: MediaUploader, startIndex: Int) {
        self.items = items
        self.media = media
        _selection = State(initialValue: min(max(startIndex, 0), max(items.count - 1, 0)))
    }

    var body: some View {
        ZStack {
            Color.black // fixed: photo viewer backdrop
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                #if os(iOS)
                TabView(selection: $selection) {
                    ForEach(items.indices, id: \.self) { index in
                        JournalImageGalleryPage(
                            item: items[index],
                            media: media,
                            pageNumber: index + 1,
                            onDismiss: { dismiss() }
                        )
                        .tag(index)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                #else
                ZStack {
                    if items.indices.contains(selection) {
                        JournalImageGalleryPage(
                            item: items[selection],
                            media: media,
                            pageNumber: selection + 1,
                            onDismiss: { dismiss() }
                        )
                        .id(selection)
                    }
                    if items.count > 1 {
                        HStack {
                            Button {
                                if selection > 0 { withAnimation { selection -= 1 } }
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.title2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                                    .background(Circle().fill(.white.opacity(0.18)))
                            }
                            .buttonStyle(.plain)
                            .disabled(selection == 0)
                            .opacity(selection == 0 ? 0.3 : 1)
                            Spacer()
                            Button {
                                if selection < items.count - 1 { withAnimation { selection += 1 } }
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.title2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                                    .background(Circle().fill(.white.opacity(0.18)))
                            }
                            .buttonStyle(.plain)
                            .disabled(selection >= items.count - 1)
                            .opacity(selection >= items.count - 1 ? 0.3 : 1)
                        }
                        .padding(.horizontal, Spacing.m)
                    }
                }
                #endif
                if items.count > 1 { thumbnailStrip }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var topBar: some View {
        HStack {
            Color.clear.frame(width: 44, height: 44)
            Spacer()
            Text("\(selection + 1) of \(items.count)")
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(.white) // fixed: photo viewer chrome
                .accessibilityLabel("Page \(selection + 1) of \(items.count)")
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white) // fixed: photo viewer chrome
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.white.opacity(0.15))) // fixed: photo viewer chrome
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close photo viewer")
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.xs)
    }

    private var thumbnailStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(items.indices, id: \.self) { index in
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) { selection = index }
                        } label: {
                            JournalImageGalleryThumbnail(item: items[index], media: media)
                                .frame(width: 44, height: 58)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .strokeBorder(
                                            index == selection ? Color.accentWarm : Color.white.opacity(0.2),
                                            lineWidth: index == selection ? 2 : 1
                                        )
                                }
                                .opacity(index == selection ? 1 : 0.6)
                        }
                        .buttonStyle(.plain)
                        .id(index)
                        .accessibilityLabel("Page \(index + 1)")
                        .accessibilityAddTraits(index == selection ? .isSelected : [])
                    }
                }
                .padding(.horizontal, Spacing.m)
            }
            .frame(height: 58)
            .padding(.vertical, Spacing.s)
            .onAppear { proxy.scrollTo(selection, anchor: .center) }
            .onChange(of: selection) { _, index in
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(index, anchor: .center) }
            }
        }
    }
}

/// One full-size page. Shows the thumbnail while the full image decrypts.
private struct JournalImageGalleryPage: View {

    let item: MediaItem
    let media: MediaUploader
    let pageNumber: Int
    let onDismiss: () -> Void

    @State private var image: PlatformImage?
    @State private var failed = false
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var dragOffset: CGFloat = 0

    private static let maxScale: CGFloat = 4
    private static let dismissThreshold: CGFloat = 120

    private var displayScale: CGFloat {
        min(max(scale * pinch, 1), Self.maxScale)
    }

    var body: some View {
        Group {
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(displayScale)
                    .offset(y: dragOffset)
                    .gesture(magnification)
                    .simultaneousGesture(dragToDismiss)
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(duration: 0.25)) { scale = scale > 1.01 ? 1 : 2 }
                    }
                    .accessibilityLabel("Page \(pageNumber), full screen")
            } else if failed {
                VStack(spacing: Spacing.s) {
                    Image(systemName: "photo")
                        .font(.system(size: 36, weight: .light))
                    Text("Photo unavailable")
                        .font(.captionText)
                }
                .foregroundStyle(.white.opacity(0.7)) // fixed: photo viewer
            } else {
                ProgressView()
                    .tint(.white) // fixed: photo viewer
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .task(id: item.s3Key) { await load() }
        .onDisappear { scale = 1 }
    }

    private func load() async {
        if image == nil, let thumbnailKey = item.thumbnailS3Key,
           let url = try? await media.localFileURL(for: thumbnailKey),
           let thumbnail = await Self.decode(url) {
            if image == nil { image = thumbnail }
        }
        if let url = try? await media.localFileURL(for: item.s3Key), let full = await Self.decode(url) {
            image = full
        } else if image == nil {
            failed = true
        }
    }

    private static func decode(_ url: URL) async -> PlatformImage? {
        await Task.detached(priority: .userInitiated) { PlatformImage.from(contentsOfFile: url.path) }.value
    }

    private var magnification: some Gesture {
        MagnificationGesture()
            .updating($pinch) { value, state, _ in state = value }
            .onEnded { value in scale = min(max(scale * value, 1), Self.maxScale) }
    }

    /// Mostly-vertical downward drag closes the viewer. Sideways drags are left
    /// to the pager, and a zoomed page ignores it.
    private var dragToDismiss: some Gesture {
        DragGesture(minimumDistance: 20)
            .onChanged { value in
                guard scale <= 1.01, value.translation.height > abs(value.translation.width) else { return }
                dragOffset = max(0, value.translation.height)
            }
            .onEnded { value in
                let vertical = value.translation.height > abs(value.translation.width)
                if scale <= 1.01, vertical, value.translation.height > Self.dismissThreshold {
                    onDismiss()
                } else {
                    withAnimation(.spring(duration: 0.25)) { dragOffset = 0 }
                }
            }
    }
}

/// Small preview for the strip: the stored thumbnail, or the full page for
/// older entries that have none.
private struct JournalImageGalleryThumbnail: View {

    let item: MediaItem
    let media: MediaUploader

    @State private var image: PlatformImage?

    var body: some View {
        ZStack {
            Color.white.opacity(0.08) // fixed: photo viewer
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .scaledToFill()
            }
        }
        .task(id: item.s3Key) {
            let key = item.thumbnailS3Key ?? item.s3Key
            guard let url = try? await media.localFileURL(for: key) else { return }
            image = await Task.detached(priority: .utility) { PlatformImage.from(contentsOfFile: url.path) }.value
        }
    }
}
