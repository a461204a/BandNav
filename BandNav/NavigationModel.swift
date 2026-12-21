import AVFoundation
import Combine
import CoreLocation
import MapKit

final class PlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()
    override init() { super.init(); completer.delegate = self; completer.resultTypes = [.address, .pointOfInterest] }
    func configure(region: MKCoordinateRegion?) { if let region { completer.region = region } }
    func search(_ text: String) { completer.queryFragment = text }
    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) { DispatchQueue.main.async { self.results = completer.results } }
}

@MainActor
final class NavigationModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var authorization: CLAuthorizationStatus = .notDetermined
    @Published var currentLocation: CLLocation?
    @Published var destination: MKMapItem?
    @Published var route: MKRoute?
    @Published var isNavigating = false
    @Published var nextInstruction = "請先規劃步行路線"
    @Published var distanceToManeuver: CLLocationDistance = 0
    @Published var remainingDistance: CLLocationDistance = 0
    @Published var eta: TimeInterval = 0
    @Published var message: String?
    let search = PlaceSearch()
    private let manager = CLLocationManager()
    private var engine = RouteFollowingEngine()
    private var lastUpdateDate: Date?
    private var lastProgress: CLLocationDistance = 0
    private var offRouteCount = 0
    private var lastReroute: Date = .distantPast
    private var fired: Set<String> = []
    private let speech = AVSpeechSynthesizer()

    override init() {
        super.init(); manager.delegate = self; manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5; manager.activityType = .fitness
        authorization = manager.authorizationStatus
    }
    func requestLocationPermission() { if authorization == .notDetermined { manager.requestWhenInUseAuthorization() } else if authorization == .authorizedAlways || authorization == .authorizedWhenInUse { manager.requestLocation() } }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { authorization = manager.authorizationStatus; if authorization == .authorizedAlways || authorization == .authorizedWhenInUse { manager.requestLocation() } }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { if let clError = error as? CLError, clError.code == .denied || clError.code == .locationUnknown { Task { await DebugLog.shared.add("定位暫時失敗（不提示）：\(error.localizedDescription)") }; return }; message = "定位錯誤：\(error.localizedDescription)"; Task { await DebugLog.shared.add("定位錯誤：\(error.localizedDescription)") } }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        currentLocation = location
        search.configure(region: MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 20_000, longitudinalMeters: 20_000))
        let elapsed = lastUpdateDate.map { Date().timeIntervalSince($0) } ?? 0; lastUpdateDate = Date()
        guard isNavigating, let route else {
            Task { await DebugLog.shared.add(String(format: "位置 %.5f, %.5f accuracy %.1fm dt %.1fs（未導航）", location.coordinate.latitude, location.coordinate.longitude, location.horizontalAccuracy, elapsed)) }
            return
        }
        let progress = engine.progress(for: location.coordinate)
        let next = engine.nextManeuver(after: progress.distanceAlongRoute)
        remainingDistance = max(0, engine.totalDistance - progress.distanceAlongRoute)
        distanceToManeuver = next.map { max(0, $0.distanceAlongRoute - progress.distanceAlongRoute) } ?? remainingDistance
        nextInstruction = next?.instruction ?? "即將抵達目的地"
        eta = route.expectedTravelTime * (engine.totalDistance > 0 ? remainingDistance / engine.totalDistance : 0)
        Task { await DebugLog.shared.add(String(format: "位置 %.5f, %.5f accuracy %.1fm dt %.1fs progress %.1fm maneuver %.1fm cross %.1fm", location.coordinate.latitude, location.coordinate.longitude, location.horizontalAccuracy, elapsed, progress.distanceAlongRoute, distanceToManeuver, progress.crossTrackDistance)) }
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 50 else { return }
        if remainingDistance <= 20 || location.distance(from: CLLocation(latitude: destination?.placemark.coordinate.latitude ?? 0, longitude: destination?.placemark.coordinate.longitude ?? 0)) <= 20 { arrive(); return }
        if progress.crossTrackDistance > 30 { offRouteCount += 1 } else { offRouteCount = 0 }
        if offRouteCount >= 3, Date().timeIntervalSince(lastReroute) >= 30 { reroute(from: location); return }
        guard let next else { return }
        let settings = UserDefaults.standard
        let thresholds: [(String, Double, String)] = [("100", 100, "remind100"), ("50", 50, "remind50"), ("turn", 12, "remindTurn")]
        for (tag, threshold, key) in thresholds where settings.object(forKey: key) == nil || settings.bool(forKey: key) {
            let marker = "\(next.distanceAlongRoute)-\(tag)"
            if distanceToManeuver <= threshold && distanceToManeuver > 0 && fired.insert(marker).inserted {
                let isTurn = tag == "turn"
                let meters = Int(max(0, distanceToManeuver).rounded())
                let title = isTurn ? "現在\(next.direction == "前方" ? next.instruction : next.direction)" : "\(next.direction) \(meters)m"
                let bodyOn = settings.object(forKey: "includeRoadName") == nil || settings.bool(forKey: "includeRoadName")
                let body = bodyOn ? next.instruction : ""
                NotificationManager.shared.sendNow(title: title, body: body)
                Task { await DebugLog.shared.add("提醒 \(title) / \(body)") }
                if settings.bool(forKey: "voiceAnnouncements") { let utterance = AVSpeechUtterance(string: isTurn ? next.instruction : "\(meters)公尺後，\(next.instruction)"); utterance.voice = AVSpeechSynthesisVoice(language: "zh-TW"); speech.speak(utterance) }
            }
        }
        lastProgress = progress.distanceAlongRoute
    }
    func resolve(_ completion: MKLocalSearchCompletion) {
        message = nil
        MKLocalSearch(request: MKLocalSearch.Request(completion: completion)).start { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                if let item = response?.mapItems.first { self.destination = item; self.planRoute() }
                else { self.message = error?.localizedDescription ?? "找不到這個地點" }
            }
        }
    }
    func planRoute() {
        guard let currentLocation, let destination else { message = "請先允許定位並選擇目的地"; return }
        let request = MKDirections.Request(); request.source = MKMapItem(placemark: MKPlacemark(coordinate: currentLocation.coordinate)); request.destination = destination; request.transportType = .walking
        MKDirections(request: request).calculate { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                guard let route = response?.routes.first else { self.message = error?.localizedDescription ?? "Apple 地圖找不到步行路線"; Task { await DebugLog.shared.add("路線錯誤：\(self.message ?? "無路線")") }; return }
                self.install(route)
            }
        }
    }
    func begin() {
        guard route != nil else { return }
        fired.removeAll(); offRouteCount = 0; lastProgress = 0
        if let location = currentLocation, let maneuver = engine.nextManeuver(after: engine.progress(for: location.coordinate).distanceAlongRoute) {
            let remaining = maneuver.distanceAlongRoute - engine.progress(for: location.coordinate).distanceAlongRoute
            if remaining < 100 { fired.insert("\(maneuver.distanceAlongRoute)-100") }
            if remaining < 50 { fired.insert("\(maneuver.distanceAlongRoute)-50") }
            if remaining <= 12 { fired.insert("\(maneuver.distanceAlongRoute)-turn") }
        }
        isNavigating = true
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation; manager.distanceFilter = 5; manager.activityType = .fitness
        manager.allowsBackgroundLocationUpdates = true; manager.pausesLocationUpdatesAutomatically = false; manager.startUpdatingLocation()
        NotificationManager.shared.requestPermission()
    }
    func stop() { isNavigating = false; manager.stopUpdatingLocation(); manager.allowsBackgroundLocationUpdates = false; Task { await DebugLog.shared.add("停止導航") } }
    private func install(_ route: MKRoute) { self.route = route; engine.load(route); message = nil; remainingDistance = route.distance; nextInstruction = engine.maneuvers.first?.instruction ?? "沿路前進"; distanceToManeuver = engine.maneuvers.first?.distanceAlongRoute ?? route.distance }
    private func reroute(from location: CLLocation) {
        guard let destination else { return }; lastReroute = Date(); offRouteCount = 0
        let request = MKDirections.Request(); request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate)); request.destination = destination; request.transportType = .walking
        MKDirections(request: request).calculate { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                if let newRoute = response?.routes.first { self.install(newRoute); self.fired.removeAll(); NotificationManager.shared.sendNow(title: "重新規劃", body: "走錯了，重新算路"); Task { await DebugLog.shared.add("重新規劃成功") } }
                else { Task { await DebugLog.shared.add("重新規劃失敗：\(error?.localizedDescription ?? "無路線")") } }
            }
        }
    }
    private func arrive() { NotificationManager.shared.sendNow(title: "已到達目的地", body: destination?.name ?? "已抵達"); Task { await DebugLog.shared.add("抵達目的地") }; stop() }
}
