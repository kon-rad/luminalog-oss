#if os(visionOS) || WORLD_TEST
import Foundation

enum WorldFailure: LocalizedError {
    case invalid, provider(Int), owner
    var errorDescription: String? {
        switch self {
        case .invalid: "Couldn’t read the image or world. Try another image."
        case .provider(let code): "Panorama request failed (HTTP \(code)). Check your fal key and balance before retrying."
        case .owner: "Reopen the original entry in your unlocked account."
        }
    }
}

private final class WorldRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum WorldPanorama {
    static func generate(jpeg: Data, key: String, model: String) async throws -> Data {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let prompt = """
        Extend the supplied view into one full equirectangular spherical photograph, 360 degrees longitude by 180 latitude.
        Keep the original view centered on the equator. Infer behind, above and below the camera from the same place.
        Make left and right edges continuously tile, level horizon at mid-height, ceiling or sky at the zenith,
        floor at the nadir with polar stretching. No borders, text, grids, inset photos or tiny planet.
        """
        guard model.range(of: #"^fal-ai/nano-banana(-[a-z0-9]+)*/edit$"#, options: .regularExpression) != nil
        else { throw WorldFailure.invalid }
        var request = URLRequest(url: URL(string: "https://fal.run/" + model)!, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue("Key " + key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("0", forHTTPHeaderField: "X-Fal-Store-IO")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "prompt": prompt, "image_urls": ["data:image/jpeg;base64," + jpeg.base64EncodedString()],
            "num_images": 1, "aspect_ratio": "16:9", "resolution": "1K", "sync_mode": true, "output_format": "png"
        ])
        try Task.checkCancellation()
        let (data, response) = try await session.data(for: request, delegate: WorldRedirectPolicy())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw WorldFailure.provider((response as? HTTPURLResponse)?.statusCode ?? 0)
        }
        struct Result: Decodable {
            struct Image: Decodable { let url: String }
            let images: [Image]
        }
        let result = try JSONDecoder().decode(Result.self, from: data)
        guard let url = result.images.first?.url,
              url.hasPrefix("data:image/"), let comma = url.firstIndex(of: ","),
              let image = Data(base64Encoded: String(url[url.index(after: comma)...])), image.count < 24_000_000
        else { throw WorldFailure.invalid }
        return image
    }
}
#endif
