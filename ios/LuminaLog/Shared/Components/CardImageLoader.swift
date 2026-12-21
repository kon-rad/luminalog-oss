import Foundation

/// Loads a card background photo to a `PlatformImage` (with an in-memory cache) so the
/// card renders the photo both on screen and inside `ImageRenderer` — which
/// cannot resolve a SwiftUI `AsyncImage`.
enum CardImageLoader {
    private static let cache = NSCache<NSURL, PlatformImage>()

    static func load(_ url: URL?) async -> PlatformImage? {
        guard let url else { return nil }
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let image = PlatformImage(data: data) else { return nil }
            cache.setObject(image, forKey: url as NSURL)
            return image
        } catch {
            return nil
        }
    }
}
