import AVFoundation
import Combine
import CoreLocation
import MapKit

final class PlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var results: [MKLocalSearchCompletion] = []
    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func configure(region: MKCoordinateRegion?) {
        if let region {
            completer.region = region
        }
    }

    func search(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            results = []
            return
        }
        completer.queryFragment = trimmed
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        DispatchQueue.main.async {
            self.results = completer.results
        }
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        DispatchQueue.main.async {
            self.results = []
        }
    }
}

@MainActor
final class NavigationModel: NSObject, ObservableObject, CLLocationManagerDelegate, AVSpeechSynthesizerDelegate {
    @Published var authorization: CLAuthorizationStatus = .notDetermined
    @Published var currentLocation: CLLocation?
    @Published var destination: MKMapItem?
    @Published var route: MKRoute?
    @Published var routeID = UUID()
    @Published var isNavigating = false
    @Published var nextInstruction = "請先規劃步行路線"
    @Published var distanceToManeuver: CLLocationDistance = 0
    @Published var remainingDistance: CLLocationDistance = 0
    @Published var eta: TimeInterval = 0
    @Published var message: String?

    let search = PlaceSearch()

    private let manager = CLLocationManager()
    private var backgroundSession: CLBackgroundActivitySession?
    private var engine = RouteFollowingEngine()
    private var lastUpdateDate: Date?
    private var lastProgress: CLLocationDistance = 0
    private var hasValidProgress = false
    private var offRouteCount = 0
    private var lastReroute: Date = .distantPast
    private var fired: Set<String> = []
    private let speech = AVSpeechSynthesizer()
    private let maxAcceptableAccuracy: CLLocationAccuracy = 30

    private let thresholds: [(tag: String, distance: CLLocationDistance, key: String)] = [
        ("turn", 12, "remindTurn"),
        ("50", 50, "remind50"),
        ("100", 100, "remind100")
    ]

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5
        manager.activityType = .fitness
        authorization = manager.authorizationStatus
        speech.delegate = self
    }

    func requestLocationPermission() {
        if authorization == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if authorization == .authorizedAlways || authorization == .authorizedWhenInUse {
            manager.requestLocation()
        }
    }

    func clearDestination() {
        destination = nil
        route = nil
        routeID = UUID()
        nextInstruction = "請先規劃步行路線"
        distanceToManeuver = 0
        remainingDistance = 0
        eta = 0
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        if authorization == .authorizedAlways || authorization == .authorizedWhenInUse {
            manager.requestLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError, clError.code == .denied || clError.code == .locationUnknown {
            DebugLog.shared.add("定位暫時失敗（不提示）：\(error.localizedDescription)")
            return
        }
        message = "定位錯誤：\(error.localizedDescription)"
        DebugLog.shared.add("定位錯誤：\(error.localizedDescription)")
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        currentLocation = location
        search.configure(region: MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 20_000, longitudinalMeters: 20_000))

        let elapsed = lastUpdateDate.map { Date().timeIntervalSince($0) } ?? 0
        lastUpdateDate = Date()

        guard isNavigating, let route else {
            DebugLog.shared.add(
                String(
                    format: "位置 %.5f, %.5f accuracy %.1fm dt %.1fs（未導航）",
                    location.coordinate.latitude,
                    location.coordinate.longitude,
                    location.horizontalAccuracy,
                    elapsed
                )
            )
            return
        }

        let accuracyValid = location.horizontalAccuracy >= 0 && location.horizontalAccuracy <= maxAcceptableAccuracy
        let progress = engine.progress(
            for: location.coordinate,
            hintDistance: hasValidProgress ? lastProgress : nil
        )
        let next = engine.nextManeuver(after: progress.distanceAlongRoute)
        remainingDistance = max(0, engine.totalDistance - progress.distanceAlongRoute)
        distanceToManeuver = next.map { max(0, $0.distanceAlongRoute - progress.distanceAlongRoute) } ?? remainingDistance
        nextInstruction = next?.instruction ?? "即將抵達目的地"
        eta = route.expectedTravelTime * (engine.totalDistance > 0 ? remainingDistance / engine.totalDistance : 0)

        DebugLog.shared.add(
            String(
                format: "位置 %.5f, %.5f accuracy %.1fm dt %.1fs progress %.1fm maneuver %.1fm cross %.1fm%@",
                location.coordinate.latitude,
                location.coordinate.longitude,
                location.horizontalAccuracy,
                elapsed,
                progress.distanceAlongRoute,
                distanceToManeuver,
                progress.crossTrackDistance,
                accuracyValid ? "" : "（精度不足略過）"
            )
        )

        guard accuracyValid else { return }

        lastProgress = progress.distanceAlongRoute
        hasValidProgress = true

        let directDistanceToDest: CLLocationDistance = destination.map { item in
            let coord = item.placemark.coordinate
            return location.distance(from: CLLocation(latitude: coord.latitude, longitude: coord.longitude))
        } ?? .greatestFiniteMagnitude

        if remainingDistance <= 20 || directDistanceToDest <= 20 {
            arrive()
            return
        }

        if progress.crossTrackDistance > 30 {
            offRouteCount += 1
        } else {
            offRouteCount = 0
        }

        if offRouteCount >= 3, Date().timeIntervalSince(lastReroute) >= 20 {
            reroute(from: location)
            return
        }

        guard let next else { return }
        evaluateAlerts(for: next, distance: distanceToManeuver)
    }

    func resolve(_ completion: MKLocalSearchCompletion) {
        message = nil
        MKLocalSearch(request: MKLocalSearch.Request(completion: completion)).start { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                if let item = response?.mapItems.first {
                    self.destination = item
                    self.planRoute()
                } else {
                    self.message = error?.localizedDescription ?? "找不到這個地點"
                }
            }
        }
    }

    func planRoute() {
        guard let currentLocation, let destination else {
            message = "請先允許定位並選擇目的地"
            return
        }
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: currentLocation.coordinate))
        request.destination = destination
        request.transportType = .walking

        MKDirections(request: request).calculate { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                guard let route = response?.routes.first else {
                    self.message = error?.localizedDescription ?? "Apple 地圖找不到步行路線"
                    DebugLog.shared.add("路線錯誤：\(self.message ?? "無路線")")
                    return
                }
                self.install(route)
            }
        }
    }

    func begin() {
        guard route != nil else { return }
        fired.removeAll()
        offRouteCount = 0
        lastProgress = 0
        hasValidProgress = false

        if let location = currentLocation {
            let currentProgress = engine.progress(for: location.coordinate).distanceAlongRoute
            lastProgress = currentProgress
            hasValidProgress = true
            markAlreadyPassedThresholds(at: currentProgress)
        }

        isNavigating = true
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 5
        manager.activityType = .fitness
        manager.allowsBackgroundLocationUpdates = true
        manager.pausesLocationUpdatesAutomatically = false
        manager.showsBackgroundLocationIndicator = true
        backgroundSession?.invalidate()
        backgroundSession = CLBackgroundActivitySession()
        manager.startUpdatingLocation()
        NotificationManager.shared.requestPermission()
        DebugLog.shared.add("開始步行導航")
    }

    func stop() {
        isNavigating = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        backgroundSession?.invalidate()
        backgroundSession = nil
        speech.stopSpeaking(at: .immediate)
        DebugLog.shared.add("停止導航")
    }

    private func install(_ route: MKRoute) {
        self.route = route
        self.routeID = UUID()
        engine.load(route)
        message = nil
        remainingDistance = route.distance
        let firstUpcoming = engine.nextManeuver(after: 0)
        nextInstruction = firstUpcoming?.instruction ?? "沿路前進"
        distanceToManeuver = firstUpcoming?.distanceAlongRoute ?? route.distance
    }

    private func markAlreadyPassedThresholds(at progress: CLLocationDistance) {
        guard let maneuver = engine.nextManeuver(after: progress) else { return }
        let remaining = maneuver.distanceAlongRoute - progress
        for item in thresholds where remaining < item.distance {
            fired.insert(markerKey(for: maneuver, tag: item.tag))
        }
    }

    private func evaluateAlerts(for next: Maneuver, distance: CLLocationDistance) {
        guard distance >= 0 else { return }
        let settings = UserDefaults.standard

        // thresholds 已由近到遠排序（12m -> 50m -> 100m），單次定位最多只觸發一則最貼近的提醒
        for (idx, item) in thresholds.enumerated() {
            guard distance <= item.distance else { continue }

            let isEnabled = settings.object(forKey: item.key) == nil || settings.bool(forKey: item.key)
            let marker = markerKey(for: next, tag: item.tag)

            if isEnabled && fired.insert(marker).inserted {
                // 將更遠的門檻一併標記為已觸發，避免短路口或 GPS 回飄重複通知
                for farther in thresholds[idx...] {
                    fired.insert(markerKey(for: next, tag: farther.tag))
                }

                let isTurn = item.tag == "turn"
                let meters = Int(max(0, distance).rounded())
                let title = notificationTitle(for: next, isTurn: isTurn, meters: meters)
                let bodyOn = settings.object(forKey: "includeRoadName") == nil || settings.bool(forKey: "includeRoadName")
                let body = bodyOn ? next.instruction : ""

                NotificationManager.shared.sendNow(title: title, body: body)
                DebugLog.shared.add("提醒 \(title)\(body.isEmpty ? "" : " / \(body)")")

                if settings.bool(forKey: "voiceAnnouncements") {
                    let spoken = isTurn ? next.instruction : "\(meters)公尺後，\(next.instruction)"
                    speak(spoken)
                }
            }
            break
        }
    }

    private func directionSymbol(for direction: String) -> String {
        switch direction {
        case "左轉", "靠左": return "← "
        case "右轉", "靠右": return "→ "
        case "微左轉": return "↖ "
        case "微右轉": return "↗ "
        case "迴轉": return "↩ "
        case "直行", "前方": return "↑ "
        default: return ""
        }
    }

    private func notificationTitle(for maneuver: Maneuver, isTurn: Bool, meters: Int) -> String {
        let prefix = directionSymbol(for: maneuver.direction)
        if isTurn {
            switch maneuver.direction {
            case "到達":
                return "即將到達"
            case "前方":
                return "\(prefix)前方轉彎"
            default:
                return "\(prefix)現在\(maneuver.direction)"
            }
        }
        return "\(prefix)\(maneuver.direction) \(meters)m"
    }

    private func markerKey(for maneuver: Maneuver, tag: String) -> String {
        "\(maneuver.index)-\(tag)"
    }

    private func reroute(from location: CLLocation) {
        guard let destination else { return }
        lastReroute = Date()
        offRouteCount = 0

        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
        request.destination = destination
        request.transportType = .walking

        MKDirections(request: request).calculate { [weak self] response, error in
            Task { @MainActor in
                guard let self else { return }
                if let newRoute = response?.routes.first {
                    self.install(newRoute)
                    self.fired.removeAll()
                    self.lastProgress = 0
                    self.hasValidProgress = false
                    self.markAlreadyPassedThresholds(at: 0)
                    NotificationManager.shared.sendNow(title: "重新規劃", body: "走錯了，重新算路")
                    DebugLog.shared.add("重新規劃成功")
                } else {
                    DebugLog.shared.add("重新規劃失敗：\(error?.localizedDescription ?? "無路線")")
                }
            }
        }
    }

    private func arrive() {
        NotificationManager.shared.sendNow(title: "已到達目的地", body: destination?.name ?? "已抵達")
        DebugLog.shared.add("抵達目的地")
        stop()
    }

    private func speak(_ text: String) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? session.setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-TW")
        speech.speak(utterance)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
