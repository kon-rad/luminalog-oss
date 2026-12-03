import Foundation

/// A public model-list snapshot shared with the web client, never credentials or inference data.
struct VeniceModelCatalog: Decodable {
    struct Model: Decodable, Identifiable, Equatable {
        let id: String
        let name: String
        let privacy: String?
    }

    let schemaVersion: Int
    let provider: String
    let updatedAt: String
    let source: String
    let models: [Model]

    static let bundled: VeniceModelCatalog = {
        guard let url = Bundle.main.url(forResource: "venice-models", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let catalog = try? JSONDecoder().decode(Self.self, from: data),
              catalog.schemaVersion == 1, catalog.provider == "venice",
              !catalog.models.isEmpty,
              catalog.models.allSatisfy({ !$0.id.isEmpty && !$0.name.isEmpty }),
              Set(catalog.models.map(\.id)).count == catalog.models.count
        else { return Self(schemaVersion: 1, provider: "venice", updatedAt: "", source: "", models: []) }
        return catalog
    }()
}
