import Combine
import CoreLocation
import Foundation
import MapKit

struct FavoritePlace: Identifiable, Codable, Equatable {
    let id: UUID
    var label: String
    var placeName: String
    var latitude: Double
    var longitude: Double
    var symbol: String

    init(
        id: UUID = UUID(),
        label: String,
        placeName: String,
        latitude: Double,
        longitude: Double,
        symbol: String = "mappin.circle.fill"
    ) {
        self.id = id
        self.label = label
        self.placeName = placeName
        self.latitude = latitude
        self.longitude = longitude
        self.symbol = symbol
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func toMapItem() -> MKMapItem {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: coordinate))
        item.name = label.isEmpty ? placeName : label
        return item
    }
}

@MainActor
final class FavoritePlacesStore: ObservableObject {
    static let shared = FavoritePlacesStore()

    @Published private(set) var places: [FavoritePlace] = []
    private let storageKey = "bandnav.favoritePlaces.v1"

    private init() {
        load()
    }

    func add(label: String, mapItem: MKMapItem, symbol: String) {
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackName = mapItem.name ?? "常用地點"
        let finalLabel = cleanLabel.isEmpty ? fallbackName : cleanLabel
        let coord = mapItem.placemark.coordinate

        // 若已有同名標籤（例如重新設定「家」或「公司」），直接覆蓋更新位置
        if let idx = places.firstIndex(where: { $0.label == finalLabel }) {
            places[idx] = FavoritePlace(
                id: places[idx].id,
                label: finalLabel,
                placeName: fallbackName,
                latitude: coord.latitude,
                longitude: coord.longitude,
                symbol: symbol
            )
        } else {
            places.append(
                FavoritePlace(
                    label: finalLabel,
                    placeName: fallbackName,
                    latitude: coord.latitude,
                    longitude: coord.longitude,
                    symbol: symbol
                )
            )
        }
        save()
    }

    func remove(id: UUID) {
        places.removeAll { $0.id == id }
        save()
    }

    func isSaved(coordinate: CLLocationCoordinate2D) -> Bool {
        let target = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return places.contains {
            target.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) < 30
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([FavoritePlace].self, from: data)
        else {
            places = []
            return
        }
        places = decoded
    }

    private func save() {
        if let encoded = try? JSONEncoder().encode(places) {
            UserDefaults.standard.set(encoded, forKey: storageKey)
        }
    }
}
